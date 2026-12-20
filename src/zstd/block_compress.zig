//! The zstd encoder's block layer (`§3.1.1.2`): one block's emission — the
//! ladder that picks Raw, RLE, or Compressed, the 3-byte Block_Header, and
//! the checksum fold — over the match finder and the two entropy writers.
//!
//! The ladder is the C's `ZSTD_compressBlock_internal` /
//! `ZSTD_entropyCompressSeqStore` (`zstd_compress.c:2888-3060,4383-4444`):
//! a block under 7 bytes is stored raw without an attempt; the entropy
//! writers' output is kept only when it beats `minGain = (size >> 6) + 2`;
//! a block whose bytes are all one value becomes an RLE block once its
//! compressed form is under 25 bytes — except the frame's first block, which
//! is never RLE (the zstd ≤ 1.4.3 CLI convention); and an all-literals
//! block carries a `nbSeq == 0` sequences section. Raw and RLE blocks do not
//! contribute to the frame's cross-block state: the entropy tables and the
//! repeat offsets revert to what the previous block left
//! (`zstd_compress.c:4424-4433`, `§3.1.1.5`).
//!
//! The checksum rides the same funnel the decoder's `frame.State` uses: a
//! Raw block's fold rides its copy, chunk by chunk while the bytes are
//! cache-hot; Compressed and RLE blocks fold through `State.recordBlock`,
//! handed exactly the block's decoded bytes. Either way each byte reaches
//! XXH64 once, in order.
//!
//! Format: docs/specs/rfc8878-zstd.txt §3.1.1.2 (blocks), §3.1.1.5
//! (the repeat offsets), §3.1.1 (the checksum).
//! Lineage: facebook/zstd v1.5.7 `zstd_compress.c` (the block emission ladder,
//! `ZSTD_compressBlock_internal` / `ZSTD_entropyCompressSeqStore`); attribution
//! in THIRD_PARTY.md.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const fastmem = @import("fastmem");

const internal = @import("../internal/root.zig");
const block = @import("block.zig");
const common = @import("common.zig");
const dfast_compress = @import("dfast_compress.zig");
const Dictionary = @import("Dictionary.zig");
const lazy_compress = @import("lazy_compress.zig");
const literals = @import("literals.zig");
const literals_compress = @import("literals_compress.zig");
const match_compress = @import("match_compress.zig");
const opt_compress = @import("opt_compress.zig");
const post_split = @import("post_split.zig");
const sequences = @import("sequences.zig");
const sequences_compress = @import("sequences_compress.zig");
const xxh64 = @import("xxh64.zig");

/// `§3.1.1.2.4` — Block_Maximum_Size's 128 KiB ceiling: the encoder's block
/// size, and the bound its scratch sizes from.
pub const max_block_size = block.max_block_size;

/// The largest sequence count one block can carry: every match is at least
/// `min_match_length` bytes, so `max_block_size / 3 + 1` sequences cover the
/// worst case.
pub const max_sequences = max_block_size / match_compress.min_match_length + 1;

/// The match finder's table cap: `hashLog = min(class hashLog, windowLog + 1)`
/// with the ladder's largest class hashLog 15. The level-3 finder's own caps
/// are `dfast_compress.long_table_entries_max` (17) and
/// `dfast_compress.small_table_entries_max` (16).
pub const hash_table_max = 1 << 15;

/// The finder-table capacity a level-capacity buffer needs: the long and
/// small table entry counts and the row tag-table byte count for the worst
/// frame a level <= `max_level` can run, dictionary-attach widths included.
/// Levels 1-3 keep their fast/dfast widths: level 1 long H15 (its dictionary
/// attach's widest class) and no small table; level 2 long H16 (the default
/// dictionary class) + small C14 (the <= 256-KiB dfast row); level 3 long
/// H17 + small C16. Levels 4-12 add dfast's H18/C18 pair (level 4), the row
/// tables' hash+tag widths (H19/H20/H21/H22 at the default row for levels
/// 5-11, H23 for level 12), and the lazy chain/btlazy2/btopt binary-tree
/// widths (level 4's C18, level 12's <= 256-KiB btlazy2 C19; the
/// <= 16-KiB btopt C15 fits inside).
///
/// Levels 16 and up switch the buffer to one shared table pool (a frame runs
/// one strategy, so no level needs the long and small tables at their
/// independent maxima at once): `pool_words` is the largest live
/// `long + small` (or `long + tag` bytes) any runtime level <= `max_level`
/// touches. Level 15's 64 MiB of tables stays the worst single-level sum
/// through level 18; level 19's default row (`H22` + `C24` = 80 MiB) is the
/// first to exceed it. The `long_entries`/`small_entries`/`tag_entries`
/// maxima still hold per table, and `pool_words` is 0 for the separate-field
/// layout below level 16.
pub const TableCapacity = struct {
    long_entries: usize,
    small_entries: usize,
    tag_entries: usize,
    /// The shared table pool's word count for the pooled layout from level
    /// 16 on; zero for the separate-field layout below level 16.
    pool_words: usize,
};

/// The finder-table capacity for a level capacity (the highest level a
/// `Buffer` serves). Comptime: the `Buffer` types size their arrays from it.
/// A capacity serves every runtime level <= `max_level`, so each row carries
/// the cumulative maxima: levels 13-15 keep level 12's H23/T23 (row lazy2)
/// and add their own btlazy2 chain widths (C22, C22, C23), while level 13's
/// own btopt runs at H19 max and levels 14-15 reach L3 only at W14 (level 13)
/// or W17/18 (levels 14-15). Levels 16-18 add no live table beyond level
/// 15's (their btopt/btultra rows top out at H22/C23 and the HC3 table is
/// separate); level 19's default row adds the 1<<24-entry chain table, and
/// its pool carries level 15's 1<<24-word sum and level 19's 1<<22 + 1<<24
/// sum, whichever is larger.
pub fn tableCapacity(comptime max_level: u8) TableCapacity {
    comptime assert(max_level >= 1);
    comptime assert(max_level <= 19);
    return switch (max_level) {
        1 => .{ .long_entries = 1 << 15, .small_entries = 0, .tag_entries = 0, .pool_words = 0 },
        2 => .{
            .long_entries = 1 << 16,
            .small_entries = 1 << 14,
            .tag_entries = 0,
            .pool_words = 0,
        },
        3 => .{
            .long_entries = dfast_compress.long_table_entries_max,
            .small_entries = dfast_compress.small_table_entries_max,
            .tag_entries = 0,
            .pool_words = 0,
        },
        4 => .{
            .long_entries = 1 << 18,
            .small_entries = 1 << 18,
            .tag_entries = 1 << 17,
            .pool_words = 0,
        },
        5, 6 => .{
            .long_entries = 1 << 19,
            .small_entries = 1 << 18,
            .tag_entries = 1 << 19,
            .pool_words = 0,
        },
        7, 8 => .{
            .long_entries = 1 << 20,
            .small_entries = 1 << 18,
            .tag_entries = 1 << 20,
            .pool_words = 0,
        },
        9 => .{
            .long_entries = 1 << 21,
            .small_entries = 1 << 18,
            .tag_entries = 1 << 21,
            .pool_words = 0,
        },
        10, 11 => .{
            .long_entries = 1 << 22,
            .small_entries = 1 << 18,
            .tag_entries = 1 << 22,
            .pool_words = 0,
        },
        12 => .{
            .long_entries = 1 << 23,
            .small_entries = 1 << 19,
            .tag_entries = 1 << 23,
            .pool_words = 0,
        },
        13 => .{
            .long_entries = 1 << 23,
            .small_entries = 1 << 22,
            .tag_entries = 1 << 23,
            .pool_words = 0,
        },
        14 => .{
            .long_entries = 1 << 23,
            .small_entries = 1 << 22,
            .tag_entries = 1 << 23,
            .pool_words = 0,
        },
        15 => .{
            .long_entries = 1 << 23,
            .small_entries = 1 << 23,
            .tag_entries = 1 << 23,
            .pool_words = 0,
        },
        16, 17, 18 => .{
            .long_entries = 1 << 23,
            .small_entries = 1 << 23,
            .tag_entries = 1 << 23,
            .pool_words = 1 << 24,
        },
        19 => .{
            .long_entries = 1 << 23,
            .small_entries = 1 << 24,
            .tag_entries = 1 << 23,
            .pool_words = 5 << 22,
        },
        else => unreachable,
    };
}

/// The HC3 table capacity a level-capacity buffer holds: zero below the
/// optimal parser, 1 << 14 for levels 11-13 (their minMatch-3 rows reach
/// only the <= 16-KiB class's windowLog 14), and 1 << 17 from level 14
/// (whose btopt rows use minMatch 3 at windowLog 17/18).
pub fn hash3Capacity(comptime max_level: u8) usize {
    comptime assert(max_level >= 1);
    comptime assert(max_level <= 19);
    if (max_level >= 14) return 1 << 17;
    if (max_level >= 11) return 1 << 14;
    return 0;
}

/// The live table widths a frame's parameters slice from the buffer:
/// `long` for the fast/dfast hash table or the lazy family's row/hash
/// table, `small` for dfast's small table or the lazy chain/btree table,
/// `tag` for the row tag table; the optimal parser's HC3 table lives in
/// `opt_compress.State` alongside the price/match tables.
pub const TableLengths = struct {
    long: usize,
    small: usize,
    tag: usize,
};

/// The table widths `params` needs (the C's `ZSTD_reset_matchState`
/// sizing, `zstd_compress.c:1994-2049`).
pub fn tableLengths(params: match_compress.Params) TableLengths {
    const hash_entries: usize = @as(usize, 1) << @intCast(params.hash_log);
    const chain_entries: usize = @as(usize, 1) << @intCast(params.chain_log);
    return switch (params.strategy) {
        .fast => .{ .long = hash_entries, .small = 0, .tag = 0 },
        .dfast => .{ .long = hash_entries, .small = chain_entries, .tag = 0 },
        .greedy, .lazy, .lazy2 => if (params.usesRow())
            .{ .long = hash_entries, .small = 0, .tag = hash_entries }
        else
            .{ .long = hash_entries, .small = chain_entries, .tag = 0 },
        .btlazy2, .btopt, .btultra, .btultra2 => .{
            .long = hash_entries,
            .small = chain_entries,
            .tag = 0,
        },
    };
}

/// The finder's position tables, as the block layer threads them: the long
/// table is the fast finder's single table and dfast's 8-byte-hash one;
/// `small` is dfast's minMatch-hash table and stays empty on fast frames.
pub const Tables = dfast_compress.Tables;

/// `MIN_CBLOCK_SIZE + 3 + 1 + 1` (`zstd_compress.c:3267-3273`): below this
/// the C does not even attempt compression.
pub const min_compressible_size = 2 + block.block_header_len + 1 + 1;

/// `rleMaxLength` (`zstd_compress.c:4112`): a block whose compressed form is
/// under 25 bytes and whose bytes are all one value becomes an RLE block.
const rle_max_length = 25;

/// The copy-and-fold chunk for a Raw block, mirroring the decoder's
/// (`block.zig`'s `raw_fold_chunk`): small enough that the source bytes are
/// still cache-resident when the fold reads them, large enough to amortize
/// the per-chunk call.
const raw_fold_chunk = 4 * 1024;

/// The per-block scratch the finder and the writers need, sized by the
/// caller: `literals` for the token stream's literals (a block's literals
/// are at most its size) and `sequences` for its sequence list (at most
/// `max_sequences` entries).
pub const Scratch = struct {
    literals: []u8,
    sequences: []sequences_compress.Sequence,
};

/// The block size the ladder's window implies (`zstd_compress.c:1816`):
/// `min(128 KiB, 1 << windowLog)`, so a small window's frame never carries a
/// block past its own Window_Size (`§3.1.1.2.4`).
pub fn blockSize(params: match_compress.Params) usize {
    return @min(max_block_size, @as(usize, 1) << @intCast(params.window_log));
}

/// `ZSTD_resolveBlockSplitterMode` (`zstd_compress.c:248-252`): the
/// post-sequence block splitter runs for a `btopt` or higher strategy when
/// the effective window log is at least 17.
pub fn postSplitterEnabled(params: match_compress.Params) bool {
    return @backingInt(params.strategy) >= @backingInt(common.Strategy.btopt) and
        params.window_log >= 17;
}

/// Rebase the fast/dfast finder's position tables on a window slide: every
/// entry that still points into the window drops by `slide`, and every entry
/// that pointed at a dropped byte becomes zero — the tables' "no candidate"
/// value, which the finders' candidate floors never read as a position.
/// `slide` is at most one block, because both callers slide right after an
/// emission (the Writer's `compact`, the one-shot's per-block base), so it
/// fits the entries' `u32` positions.
pub fn rebaseTable(tables: Tables, slide: usize) void {
    assert(slide > 0);
    assert(slide <= max_block_size);
    const drop: u32 = @intCast(slide);
    for (tables.long) |*entry| {
        entry.* = if (entry.* >= drop) entry.* - drop else 0;
    }
    for (tables.small) |*entry| {
        entry.* = if (entry.* >= drop) entry.* - drop else 0;
    }
}

/// Rebase one table whose entries are virtual indices (slice position plus
/// two): the C's `ZSTD_reduceTable` (`zstd_compress.c:2606-2655`), dropping
/// entries below the slide plus `ZSTD_WINDOW_START_INDEX` and optionally
/// preserving btlazy2's unsorted mark (1).
fn rebaseVirtual(table: []u32, slide: usize, preserve_mark: bool) void {
    const drop: u32 = @intCast(slide);
    const threshold: u32 = drop + 2;
    for (table) |*entry| {
        if (preserve_mark and entry.* == 1) {
            entry.* = 1;
        } else if (entry.* < threshold) {
            entry.* = 0;
        } else {
            entry.* -= drop;
        }
    }
}

/// Rebase the frame's finder tables and lazy state on a window slide of
/// `slide` bytes. Fast and dfast entries are slice-relative positions; the
/// lazy family's are virtual indices (the row matcher's tag rows carry no
/// positions and stay untouched), and the binary tree preserves its unsorted
/// mark (`ZSTD_reduceTable_btlazy2`).
pub fn rebaseFrame(
    state: *State,
    tables: Tables,
    params: match_compress.Params,
    slide: usize,
) void {
    assert(slide > 0);
    assert(slide <= max_block_size);
    switch (params.strategy) {
        .fast => rebaseTable(tables, slide),
        .dfast => rebaseTable(tables, slide),
        .greedy, .lazy, .lazy2 => {
            rebaseVirtual(tables.long, slide, false);
            if (params.usesRow()) {
                // Row entries live in the hash table; the tag table holds
                // only tag bytes and row heads, which a slide does not move.
            } else {
                rebaseVirtual(tables.small, slide, false);
            }
            state.finder.rebase(slide);
        },
        .btlazy2 => {
            rebaseVirtual(tables.long, slide, false);
            rebaseVirtual(tables.small, slide, true);
            state.finder.rebase(slide);
        },
        .btopt, .btultra, .btultra2 => {
            rebaseVirtual(tables.long, slide, false);
            rebaseVirtual(tables.small, slide, false);
            if (state.opt) |opt| {
                opt.rebase(state.opt_hash3, slide, state.opt_base_shift);
            }
        },
    }
}

/// One frame's encoding state, threaded through its blocks: the entropy
/// layers' cross-block tables, the repeat offsets, and the checksum.
pub const State = struct {
    /// The Huffman tree a Treeless_Literals_Block reuses (`§3.1.1.3.1`), one
    /// per frame.
    literals: literals_compress.State,
    /// The three sequence tables a Repeat_Mode reuses (`§3.1.1.3.2.1`), one
    /// per frame.
    sequences: sequences_compress.State,
    /// `§3.1.1.5` — the repeat offsets, seeded {1, 4, 8}.
    rep: [3]u32,
    /// `§3.1.1` — the decoded bytes' XXH64, folded per block exactly as the
    /// decoder's `frame.State` folds it: Raw blocks inside their copy
    /// (`writeRaw`), Compressed and RLE blocks through `recordBlock`.
    checksum: xxh64.State,
    /// `§3.1.1.2.1` — the frame's first block is never RLE (the zstd ≤
    /// 1.4.3 CLI compatibility rule).
    first_block: bool,
    /// The lazy-family finder's cross-block insertion state (`nextToUpdate`,
    /// lazy skipping); the fast and dfast finders keep everything in their
    /// position tables.
    finder: lazy_compress.State,
    /// The optimal parser's per-frame state (the price model, match tables,
    /// HC3 table, and insertion cursors), held in the caller's `Buffer` for
    /// levels that can run `btopt`; null on the fast/dfast/lazy families.
    opt: ?*opt_compress.State = null,
    /// The HC3 storage the parser's buffer lent it (`hash3Capacity` entries);
    /// empty for levels that never run the optimal parser.
    opt_hash3: []u32,
    /// `btultra2`'s `ZSTD_initStats_ultra` window-base shift (`base -=
    /// srcSize` on the first block): the persistent offset between slice
    /// positions and the C's virtual indices. Held here rather than in
    /// `opt_compress.State` so the level-capacity buffer sizes stay pinned.
    opt_base_shift: u32,

    /// A frame's encoding state before its first block: empty entropy tables,
    /// the §3.1.1.5 repcode seed, and the first-block rule armed.
    pub const init: State = .{
        .literals = .empty,
        .sequences = .empty,
        .rep = sequences.repeat_offsets_start,
        .checksum = .init,
        .first_block = true,
        .finder = lazy_compress.State.init,
        .opt = null,
        .opt_hash3 = &.{},
        .opt_base_shift = 0,
    };

    /// Fold one Compressed or RLE block's decoded bytes — the block's source
    /// region — into the checksum. The decoder's `frame.State.recordBlock`
    /// is the same fold on the same bytes; a Raw block folds through its own
    /// copy instead (`writeRaw`), the decoder's `recordRawBlock` discipline.
    pub fn recordBlock(state: *State, block_source: []const u8) void {
        state.checksum.update(block_source);
    }
};

/// Seed the frame's cross-block state from a dictionary
/// (`ZSTD_resetCCtx_byAttachingCDict`'s `ZSTD_memcpy(prevCBlock,
/// &cdict->cBlockState, ...)`, `zstd_compress.c:2378-2381`): the literals
/// tree and the three sequence tables, each with its `ZSTD_loadCEntropy`
/// promotion (`repeat_valid`), and the repcodes from the dictionary's 12
/// bytes in place of the {1,4,8} seed. A raw dictionary has no entropy: only
/// the repcodes are its own (they are the default anyway).
pub fn seedFromDict(state: *State, dict: *const Dictionary) void {
    if (!dict.has_entropy) return;
    state.literals = .{
        .table = dict.literals_table_compress,
        .repeat = if (dict.literals_repeat_valid) .valid else .check,
    };
    inline for ([_]sequences.Alphabet{
        .offsets,
        .match_lengths,
        .literals_lengths,
    }) |alphabet| {
        const index = @backingInt(alphabet);
        state.sequences.tables.set(alphabet, .{ .fse = &dict.sequence_tables_compress[index] });
        if (dict.sequence_repeat_valid.contains(alphabet)) {
            state.sequences.repeat.set(alphabet, .valid);
        }
    }
    state.rep = dict.repeat_offsets;
}

/// A frame's dictionary, as its blocks see it: the content (virtual past),
/// the CDict tables the attach scan looks up (one at level 1, the long+small
/// pair at level 3), and the window arithmetic the copy path updates per block
/// (`ZSTD_checkDictValidity` and `ZSTD_window_enforceMaxDist`,
/// `zstd_compress.c:4629-4630`). The zero value is a frame with no dictionary.
pub const Dict = struct {
    /// The dictionary content; empty when the frame has none.
    content: []const u8,
    /// The CDict match table view for the fast attach path; `null` when the
    /// frame's own table was pre-filled instead (the copy path) or the frame
    /// runs dfast.
    table: ?match_compress.DictView,
    /// The CDict match table views for the dfast attach path; `null` on the
    /// copy path or on fast frames.
    dfast: ?dfast_compress.DictView,
    /// The frame's declared Window_Size (`§3.1.1.1.2`): past it the content
    /// stops being addressable (`§5`).
    window_size: usize,
    /// The frame position of `source[0]`: 0 for the one-shot, the writer's
    /// retained-history origin otherwise.
    frame_start: usize,
    /// The C's `window.lowLimit` and `window.dictLimit`, in virtual indices
    /// (the content starts at 0, the frame's output follows it).
    low_limit: usize,
    dict_limit: usize,
    /// The C's `loadedDictEnd != 0`: whether the content is still
    /// addressable.
    valid: bool,

    /// The zero value: a frame with no dictionary.
    pub const empty: Dict = .{
        .content = &.{},
        .table = null,
        .dfast = null,
        .window_size = 0,
        .frame_start = 0,
        .low_limit = 0,
        .dict_limit = 0,
        .valid = false,
    };

    /// The C's per-block window arithmetic, run before every block.
    fn advance(dict: *Dict, block_start: usize, block_end: usize) void {
        const content_len = dict.content.len;
        // `ZSTD_checkDictValidity`: "For simplification, if window size is
        // reached anywhere within next block, the dictionary is invalidated
        // for the entire block."
        if (dict.valid and dict.frame_start + block_end > dict.window_size) dict.valid = false;
        // `ZSTD_window_enforceMaxDist`: the candidate floor rises with the
        // window, and the dictionary is dropped once it falls out.
        const loaded = if (dict.valid) content_len else 0;
        const block_start_index = content_len + dict.frame_start + block_start;
        if (block_start_index > dict.window_size + loaded) {
            const new_low_limit = block_start_index - dict.window_size;
            if (dict.low_limit < new_low_limit) dict.low_limit = new_low_limit;
            if (dict.dict_limit < dict.low_limit) dict.dict_limit = dict.low_limit;
            dict.valid = false;
        }
    }

    /// The C's `ZSTD_getLowestMatchIndex` for the copy path: the lowest table
    /// entry that may be a candidate for a block ending at `block_end`.
    fn candidateFloor(dict: *const Dict, block_end: usize) usize {
        if (dict.valid) return dict.low_limit;
        const end_index = dict.content.len + dict.frame_start + block_end;
        if (end_index - dict.low_limit > dict.window_size) return end_index - dict.window_size;
        return dict.low_limit;
    }
};

/// Scan one block's token stream into `store`: the level's finder — the
/// plain, attach, or copy scan, after the per-block window arithmetic above.
fn scanBlock(
    dict: *Dict,
    state: *State,
    params: match_compress.Params,
    tables: Tables,
    source: []const u8,
    block_start: usize,
    block_size: usize,
    store: *match_compress.Store,
) void {
    switch (params.strategy) {
        .fast => scanBlockFast(
            dict,
            state,
            params,
            tables,
            source,
            block_start,
            block_size,
            store,
        ),
        .dfast => scanBlockDfast(
            dict,
            state,
            params,
            tables,
            source,
            block_start,
            block_size,
            store,
        ),
        .greedy, .lazy, .lazy2, .btlazy2 => {
            // The implemented levels' dictionaries are refused before a
            // frame starts (`encode.Error.DictionaryUnsupported`), so the
            // lazy family only runs the no-dictionary scan.
            assert(dict.content.len == 0);
            lazy_compress.find(
                source,
                block_start,
                block_size,
                params,
                tables.long,
                tables.small,
                tables.tag,
                &state.finder,
                &state.rep,
                store,
            );
        },
        .btopt, .btultra, .btultra2 => {
            // Levels 11-19's optimal-parser classes run no dictionary: the
            // refusal is in `encode`/`Writer` before a frame starts.
            assert(dict.content.len == 0);
            assert(state.opt != null);
            opt_compress.find(
                source,
                block_start,
                block_size,
                params,
                tables.long,
                tables.small,
                state.opt_hash3,
                state.opt.?,
                &state.opt_base_shift,
                &state.rep,
                store,
            );
        },
    }
}

/// The level-1 finder's dispatch (`match_compress.find` and its two
/// dictionary variants).
fn scanBlockFast(
    dict: *Dict,
    state: *State,
    params: match_compress.Params,
    tables: Tables,
    source: []const u8,
    block_start: usize,
    block_size: usize,
    store: *match_compress.Store,
) void {
    const hash_table = tables.long;
    if (dict.content.len == 0) {
        match_compress.find(source, block_start, block_size, params, hash_table, &state.rep, store);
        return;
    }
    dict.advance(block_start, block_start + block_size);
    if (dict.table) |table| {
        // The attach path; once the content expires, the C's own dispatch
        // falls back to the plain scan (`ZSTD_matchState_dictMode`).
        if (dict.valid) {
            match_compress.findDict(
                source,
                block_start,
                block_size,
                params,
                hash_table,
                .{ .content = dict.content, .table = table },
                dict.frame_start,
                &state.rep,
                store,
            );
        } else {
            match_compress.find(
                source,
                block_start,
                block_size,
                params,
                hash_table,
                &state.rep,
                store,
            );
        }
        return;
    }
    // The copy path: the frame's table already holds the dictionary's
    // entries, and the scan's floor decides which of them are still
    // addressable.
    match_compress.findExtDict(
        source,
        block_start,
        block_size,
        params,
        hash_table,
        dict.content,
        dict.dict_limit,
        dict.candidateFloor(block_start + block_size),
        &state.rep,
        store,
    );
}

/// The level-3 finder's dispatch (`dfast_compress.find` and its two
/// dictionary variants).
fn scanBlockDfast(
    dict: *Dict,
    state: *State,
    params: match_compress.Params,
    tables: Tables,
    source: []const u8,
    block_start: usize,
    block_size: usize,
    store: *match_compress.Store,
) void {
    if (dict.content.len == 0) {
        dfast_compress.find(
            source,
            block_start,
            block_size,
            params,
            tables.long,
            tables.small,
            &state.rep,
            store,
        );
        return;
    }
    dict.advance(block_start, block_start + block_size);
    if (dict.dfast) |dict_tables| {
        // The attach path; once the content expires, the C's own dispatch
        // falls back to the plain scan (`ZSTD_matchState_dictMode`).
        if (dict.valid) {
            dfast_compress.findDict(
                source,
                block_start,
                block_size,
                params,
                tables.long,
                tables.small,
                .{ .content = dict.content, .tables = dict_tables },
                dict.frame_start,
                &state.rep,
                store,
            );
        } else {
            dfast_compress.find(
                source,
                block_start,
                block_size,
                params,
                tables.long,
                tables.small,
                &state.rep,
                store,
            );
        }
        return;
    }
    // The copy path: the frame's tables already hold the dictionary's
    // entries (tags stripped), and the scan's floor decides which of them are
    // still addressable.
    dfast_compress.findExtDict(
        source,
        block_start,
        block_size,
        params,
        tables.long,
        tables.small,
        dict.content,
        dict.dict_limit,
        dict.candidateFloor(block_start + block_size),
        &state.rep,
        store,
    );
}

/// Write one block — its 3-byte Block_Header and Block_Content — for
/// `source[block_start..][0..block_size]` into `target`, folding the block's
/// source bytes into the frame checksum. Returns the bytes written, which
/// `last_block` marks as the frame's last.
///
/// The block is Raw, RLE, or Compressed by the ladder above. `target` must
/// hold whatever the block turns out to need; the raw form —
/// `block_size + block_header_len` — always fits when the caller's bound is
/// `encode.maxCompressedLength`. A smaller target can still work when the
/// block compresses, and fails `error.BufferTooSmall` before any write that
/// would pass its end.
///
/// `tables` are the finder's position tables (`1 << params.hash_log` long
/// entries, `1 << params.chain_log` small ones at level 3; both zeroed) and
/// belong to the frame: their entries are frame offsets, so the caller keeps
/// them across the frame's blocks.
pub fn writeBlock(
    state: *State,
    dict: *Dict,
    scratch: *Scratch,
    params: match_compress.Params,
    tables: Tables,
    source: []const u8,
    block_start: usize,
    block_size: usize,
    target: []u8,
    last_block: bool,
) error{BufferTooSmall}!usize {
    assert(block_size > 0);
    assert(block_start + block_size <= source.len);
    assert(block_size <= max_block_size);
    assert(scratch.literals.len >= block_size);
    // Every sequence carries a match of at least `min_match_length` bytes,
    // so `block_size / min_match_length + 1` entries cover the block; the
    // one-shot's `max_sequences` is that bound at `max_block_size`.
    assert(scratch.sequences.len >= block_size / match_compress.min_match_length + 1);
    if (target.len < block.block_header_len) return error.BufferTooSmall;
    const written = try if (block_size < min_compressible_size)
        writeRaw(state, target, source[block_start..][0..block_size], last_block)
    else if (postSplitterEnabled(params))
        writeSplitBlock(
            state,
            dict,
            scratch,
            params,
            tables,
            source,
            block_start,
            block_size,
            target,
            last_block,
        )
    else
        writeCompressible(
            state,
            dict,
            scratch,
            params,
            tables,
            source,
            block_start,
            block_size,
            target,
            last_block,
        );
    // `ZSTD_compressBlock_internal`'s tail (`zstd_compress.c:4168-4171`):
    // "We check that dictionaries have offset codes available for the first
    // block. After the first block, the offcode table might not have large
    // enough codes to represent the offsets in the data." The offsets
    // alphabet's dictionary promotion (`FSE_repeat_valid`) lasts exactly one
    // block; from the second on the ladder sees `FSE_repeat_check` and never
    // selects Repeat for it.
    if (state.sequences.repeat.get(.offsets) == .valid) {
        state.sequences.repeat.set(.offsets, .check);
    }
    state.first_block = false;
    return written;
}

/// The compressible block's path: scan the token stream, attempt the entropy
/// sections, and pick the block form the ladder keeps.
fn writeCompressible(
    state: *State,
    dict: *Dict,
    scratch: *Scratch,
    params: match_compress.Params,
    tables: Tables,
    source: []const u8,
    block_start: usize,
    block_size: usize,
    target: []u8,
    last_block: bool,
) error{BufferTooSmall}!usize {
    const block_source = source[block_start..][0..block_size];
    var store: match_compress.Store = .init(scratch.literals, scratch.sequences);
    // The find and the entropy attempt both mutate the cross-block state; a
    // block that is not kept reverts it below. The reps must be captured
    // BEFORE the find: `find` updates them in place as it emits matches,
    // and RFC 8878 §3.1.1.5 skips non-Compressed blocks for offset history
    // — a Raw/RLE revert that restores the post-find values is a no-op and
    // leaves the history advanced (the C restores `dRepOriginal`, captured
    // before its find: zstd_compress.c:4155-4160). The sequences state is
    // snapshotted by header: the attempt builds tables only into slots the
    // header does not name, so the 12 KiB of table storage never needs
    // copying either way.
    const literals_before = state.literals;
    const sequences_before = state.sequences.header();
    const rep_before = state.rep;
    scanBlock(dict, state, params, tables, source, block_start, block_size, &store);
    const compressed_size = writeEntropy(
        state,
        store.literals[0..store.literals_len],
        store.sequences[0..store.sequence_count],
        block_size,
        params.strategy,
        target[block.block_header_len..],
    );
    // A block whose compressed form is under 25 bytes and whose bytes are
    // all one value is an RLE block — including when the entropy path
    // bailed to raw (`zstd_compress.c:4424-4433`).
    const keep_rle = !state.first_block and
        (compressed_size orelse 0) < rle_max_length and
        isRle(block_source);
    if (keep_rle or compressed_size == null) {
        state.literals = literals_before;
        state.sequences.restore(&sequences_before);
        state.rep = rep_before;
        if (keep_rle) return writeRle(state, target, block_source, last_block);
        return writeRaw(state, target, block_source, last_block);
    }
    const size = compressed_size.?;
    writeBlockHeader(target[0..block.block_header_len], last_block, .compressed, size);
    state.recordBlock(block_source);
    return block.block_header_len + size;
}

/// The `ZSTD_compressBlock_splitBlock` path (`zstd_compress.c:4255-4380`):
/// scan the block, derive its post-sequence partitions against the frame's
/// pre-block entropy state, and emit each partition as its own block with
/// the repeat-offset reconciliation (`ZSTD_seqStore_resolveOffCodes`) across
/// them. Returns the total emitted bytes (all partition headers included).
fn writeSplitBlock(
    state: *State,
    dict: *Dict,
    scratch: *Scratch,
    params: match_compress.Params,
    tables: Tables,
    source: []const u8,
    block_start: usize,
    block_size: usize,
    target: []u8,
    last_block: bool,
) error{BufferTooSmall}!usize {
    const literals_before = state.literals;
    const rep_before = state.rep;
    var store: match_compress.Store = .init(scratch.literals, scratch.sequences);
    scanBlock(dict, state, params, tables, source, block_start, block_size, &store);
    var partitions: [post_split.partitions_len]u32 = undefined;
    const num_splits = post_split.deriveBlockSplits(
        &store,
        &literals_before,
        &state.sequences,
        params.strategy,
        &partitions,
    );
    var d_rep = rep_before;
    var c_rep = rep_before;
    if (num_splits == 0) {
        const chunk = post_split.chunkOf(&store, 0, store.sequence_count);
        const emitted = try emitSeqStore(
            state,
            chunk.literals,
            store.sequences[0..store.sequence_count],
            source[block_start..][0..block_size],
            target,
            last_block,
            params.strategy,
            false,
            &d_rep,
            &c_rep,
        );
        if (!emitted.compressed) state.rep = rep_before;
        return emitted.written;
    }
    var literal_cursor: usize = 0;
    var source_cursor: usize = 0;
    var source_total: usize = 0;
    var written_total: usize = 0;
    var index: usize = 0;
    while (index <= num_splits) : (index += 1) {
        const start: usize = if (index == 0) 0 else partitions[index - 1];
        const end: usize = partitions[index];
        const last_partition = index == num_splits;
        const chunk_sequences = store.sequences[start..end];
        const literal_end: usize = if (end == store.sequence_count)
            store.literals_len
        else blk: {
            var length = literal_cursor;
            for (chunk_sequences) |sequence| length += sequence.literals_length;
            break :blk length;
        };
        const chunk_literals = store.literals[literal_cursor..literal_end];
        var source_bytes: usize = 0;
        for (chunk_sequences) |sequence| {
            source_bytes += sequence.literals_length + sequence.match_length;
        }
        source_total += source_bytes;
        if (last_partition) source_bytes += block_size - source_total;
        const source_slice = source[block_start + source_cursor ..][0..source_bytes];
        const emitted = try emitSeqStore(
            state,
            chunk_literals,
            chunk_sequences,
            source_slice,
            target[written_total..],
            last_partition and last_block,
            params.strategy,
            true,
            &d_rep,
            &c_rep,
        );
        written_total += emitted.written;
        literal_cursor = literal_end;
        source_cursor += source_bytes;
    }
    assert(source_cursor == block_size);
    state.rep = d_rep;
    return written_total;
}

/// What one partition's emission was stored as.
const Emitted = struct {
    written: usize,
    compressed: bool,
};

/// `ZSTD_compressSeqStore_singleBlock` (`zstd_compress.c:4099-4190`): emit
/// one block's worth of token stream. A partition first reconciles the
/// compression and simulated-decompression repeat-offset histories
/// (`ZSTD_seqStore_resolveOffCodes`); Raw and RLE blocks keep the previous
/// entropy state and reset the simulated decompression history, Compressed
/// blocks commit both. `d_rep` is the decompression-side history, `c_rep`
/// the compression-side one.
fn emitSeqStore(
    state: *State,
    literals_slice: []const u8,
    sequences_list: []sequences_compress.Sequence,
    source_slice: []const u8,
    target: []u8,
    last_block: bool,
    strategy: match_compress.Strategy,
    is_partition: bool,
    d_rep: *[3]u32,
    c_rep: *[3]u32,
) error{BufferTooSmall}!Emitted {
    assert(target.len >= block.block_header_len);
    const d_rep_original = d_rep.*;
    if (is_partition) resolveOffCodes(d_rep, c_rep, sequences_list);
    const literals_before = state.literals;
    const sequences_before = state.sequences.header();
    const compressed_size = writeEntropy(
        state,
        literals_slice,
        sequences_list,
        source_slice.len,
        strategy,
        target[block.block_header_len..],
    );
    const keep_rle = !state.first_block and
        (compressed_size orelse 0) < rle_max_length and
        isRle(source_slice);
    if (keep_rle or compressed_size == null) {
        state.literals = literals_before;
        state.sequences.restore(&sequences_before);
        d_rep.* = d_rep_original;
        if (state.sequences.repeat.get(.offsets) == .valid) {
            state.sequences.repeat.set(.offsets, .check);
        }
        const written = if (keep_rle)
            try writeRle(state, target, source_slice, last_block)
        else
            try writeRaw(state, target, source_slice, last_block);
        return .{ .written = written, .compressed = false };
    }
    const size = compressed_size.?;
    writeBlockHeader(target[0..block.block_header_len], last_block, .compressed, size);
    state.recordBlock(source_slice);
    if (state.sequences.repeat.get(.offsets) == .valid) {
        state.sequences.repeat.set(.offsets, .check);
    }
    return .{ .written = block.block_header_len + size, .compressed = true };
}

/// `ZSTD_resolveRepcodeToRawOffset` (`zstd_compress.c:4040-4055`): the raw
/// offset an `off_base` repcode selects from `rep`, with the literals-length
/// zero shift. `off_base` must be a repcode (1-3).
fn resolveRepcodeToRawOffset(rep: [3]u32, off_base: u32, ll0: bool) u32 {
    assert(off_base >= 1);
    assert(off_base <= 3);
    const adjusted: u32 = (off_base - 1) + @intFromBool(ll0);
    if (adjusted == 3) return rep[0] -% 1;
    assert(adjusted < 3);
    return rep[adjusted];
}

/// `ZSTD_seqStore_resolveOffCodes` (`zstd_compress.c:4070-4097`): walk one
/// partition's sequences, replacing a repcode whose raw offset differs
/// between the decompression-side and compression-side histories with its
/// explicit offset (`OFFSET_TO_OFFBASE`), and advance both histories. The
/// compression-side history always follows the original sequence; the
/// decompression-side follows the possibly-rewritten one.
fn resolveOffCodes(
    d_rep: *[3]u32,
    c_rep: *[3]u32,
    sequences_list: []sequences_compress.Sequence,
) void {
    for (sequences_list) |*sequence| {
        const ll0 = sequence.literals_length == 0;
        const off_base = sequence.offset_value;
        assert(off_base > 0);
        if (off_base <= 3) {
            const d_raw = resolveRepcodeToRawOffset(d_rep.*, off_base, ll0);
            const c_raw = resolveRepcodeToRawOffset(c_rep.*, off_base, ll0);
            if (d_raw != c_raw) {
                sequence.offset_value = c_raw + 3;
            }
        }
        updateRep(d_rep, sequence.offset_value, ll0);
        updateRep(c_rep, off_base, ll0);
    }
}

/// `ZSTD_updateRep` (`zstd_compress_internal.h:818-835`) over the sequence
/// store's `off_base` numbering (1-3 repcodes, 4+ offset+3).
fn updateRep(rep: *[3]u32, off_base: u32, ll0: bool) void {
    assert(off_base > 0);
    if (off_base > 3) {
        rep[2] = rep[1];
        rep[1] = rep[0];
        rep[0] = off_base - 3;
        return;
    }
    const rep_code = off_base - 1 + @as(u32, @intFromBool(ll0));
    if (rep_code > 0) {
        const current_offset = if (rep_code == 3) rep[0] -% 1 else rep[rep_code];
        rep[2] = if (rep_code >= 2) rep[1] else rep[2];
        rep[1] = rep[0];
        rep[0] = current_offset;
    }
}

/// The entropy attempt (`ZSTD_entropyCompressSeqStore`): the literals
/// section, then the sequences section, kept only when the total beats the
/// minGain margin (`zstd_compress.c:3033`). Null when the block should be
/// stored instead — either writer bailing out (the C's `cSize == 0`), or
/// the margin.
fn writeEntropy(
    state: *State,
    literals_slice: []const u8,
    sequences_list: []const sequences_compress.Sequence,
    block_size: usize,
    strategy: match_compress.Strategy,
    target: []u8,
) ?usize {
    // `SUSPECT_UNCOMPRESSIBLE_LITERAL_RATIO` (`zstd_compress.c:2886,2924`):
    // a block with no sequences, or at least 20 literals per sequence, is
    // suspect — the literals writer's two-sample fast path then decides
    // before the full histogram's price is paid. This is what keeps an
    // incompressible block's entropy attempt at two 4-KiB sample histograms
    // instead of the full ladder.
    const suspect_uncompressible = sequences_list.len == 0 or
        literals_slice.len / sequences_list.len >= 20;
    const literals_len = literals_compress.write(
        literals_slice,
        target,
        &state.literals,
        suspect_uncompressible,
        strategy,
    ) catch return null;
    const sequences_len = sequences_compress.write(
        target[literals_len..],
        sequences_list,
        &state.sequences,
        strategy,
    ) catch return null;
    const compressed_size = literals_len + sequences_len;
    if (compressed_size >= block_size - minGain(block_size, strategy)) return null;
    return compressed_size;
}

/// `ZSTD_minGain` (`zstd_compress_internal.h:677-683`): `(srcSize >> minlog)
/// + 2`, with `minlog` 6 through btopt and `strategy - 1` from btultra on.
/// The margin is also the safety that keeps a Compressed block's size under
/// a single-segment frame's Block_Maximum_Size.
fn minGain(source_len: usize, strategy: common.Strategy) usize {
    const value: u32 = @backingInt(strategy);
    const minlog: u5 = if (value >= @backingInt(common.Strategy.btultra))
        @intCast(value - 1)
    else
        6;
    return (source_len >> minlog) + 2;
}

/// `ZSTD_noCompressBlock` (`zstd_compress.c:4778-4790`): the 3-byte header
/// and the bytes verbatim. The checksum fold rides the copy, chunk by chunk,
/// the decoder's Raw-block discipline (`block.decodeRaw`).
fn writeRaw(
    state: *State,
    target: []u8,
    block_source: []const u8,
    last_block: bool,
) error{BufferTooSmall}!usize {
    if (target.len < block.block_header_len + block_source.len) return error.BufferTooSmall;
    writeBlockHeader(target[0..block.block_header_len], last_block, .raw, block_source.len);
    const out = target[block.block_header_len..][0..block_source.len];
    var done: usize = 0;
    while (done < block_source.len) {
        const chunk = @min(block_source.len - done, raw_fold_chunk);
        fastmem.copy(u8, out[done..][0..chunk], block_source[done..][0..chunk]);
        state.checksum.update(block_source[done..][0..chunk]);
        done += chunk;
    }
    return block.block_header_len + block_source.len;
}

/// `ZSTD_rleCompressBlock` (`zstd_compress_internal.h:660-670`): a header
/// whose Block_Size is the repeat count, and the one content byte. The
/// checksum folds through `recordBlock` (the decoder's RLE path).
fn writeRle(
    state: *State,
    target: []u8,
    block_source: []const u8,
    last_block: bool,
) error{BufferTooSmall}!usize {
    assert(block_source.len > 0);
    if (target.len < block.block_header_len + 1) return error.BufferTooSmall;
    writeBlockHeader(target[0..block.block_header_len], last_block, .rle, block_source.len);
    target[block.block_header_len] = block_source[0];
    state.recordBlock(block_source);
    return block.block_header_len + 1;
}

/// `§3.1.1.2` — the 3-byte Block_Header: Last_Block in bit 0, Block_Type in
/// bits 1-2, Block_Size in bits 3-23, little-endian. `target` must be
/// exactly `block.block_header_len` bytes.
pub fn writeBlockHeader(
    target: []u8,
    last_block: bool,
    block_type: block.BlockType,
    block_size: usize,
) void {
    assert(target.len == block.block_header_len);
    assert(block_size <= 0x1fffff);
    const header: u24 = @intFromBool(last_block) +
        (@as(u24, @backingInt(block_type)) << 1) +
        (@as(u24, @intCast(block_size)) << 3);
    common.writeInt(u24, target[0..block.block_header_len], header);
}

/// `ZSTD_isRLE` (`zstd_compress.c:3572-3589`): whether every byte of the
/// block is the same value.
fn isRle(block_source: []const u8) bool {
    assert(block_source.len > 0);
    const value: u64 = @as(u64, block_source[0]) * 0x0101_0101_0101_0101;
    var index: usize = 0;
    while (index + 8 <= block_source.len) : (index += 8) {
        if (common.readInt(u64, block_source[index..][0..8]) != value) return false;
    }
    while (index < block_source.len) : (index += 1) {
        if (block_source[index] != block_source[0]) return false;
    }
    return true;
}

// ---------------------------------------------------------------------------
// Tests. Spec: docs/specs/rfc8878-zstd.txt §3.1.1.2 (the block
// header and the three types), §3.1.1.2.3 (RLE), §3.1.1.2.4 (Block_Size and
// the minGain margin), §3.1.1 (the checksum). Every block the layer emits is
// decoded back through the landed decoder (`block.decode`) and its bytes
// past the write checked.
// ---------------------------------------------------------------------------

/// Fill `buf` with repetitions of `phrase`.
fn fill(buf: []u8, phrase: []const u8) void {
    var index: usize = 0;
    while (index < buf.len) {
        const length = @min(phrase.len, buf.len - index);
        fastmem.copy(u8, buf[index..][0..length], phrase[0..length]);
        index += length;
    }
}

/// The block-layer test rig: a frame state, the scratch, and the tables.
const Rig = struct {
    state: State,
    literals: [max_block_size]u8 = undefined,
    sequence_buffer: [max_sequences]sequences_compress.Sequence = undefined,
    long_table: [dfast_compress.long_table_entries_max]u32 = @splat(0),
    small_table: [dfast_compress.small_table_entries_max]u32 = @splat(0),
    params: match_compress.Params,

    fn scratch(rig: *Rig) Scratch {
        return .{ .literals = &rig.literals, .sequences = &rig.sequence_buffer };
    }

    /// The finder's tables, sliced to the parameters' widths as the callers
    /// slice them.
    fn tables(rig: *Rig) Tables {
        return .{
            .long = rig.long_table[0 .. @as(usize, 1) << @intCast(rig.params.hash_log)],
            .small = rig.small_table[0 .. @as(usize, 1) << @intCast(rig.params.chain_log)],
            .tag = &.{},
        };
    }
};

/// Emit the frame's first block from `source` and decode it back through
/// `block.decode`, checking the output against the source and the bytes past
/// it. The block layer's own round trip, one layer below the one-shot.
fn expectBlockRoundTrip(rig: *Rig, source: []const u8, block_size: usize) !void {
    var target: [max_block_size + 64]u8 = undefined;
    internal.sentinel.fill(&target);
    var scratch = rig.scratch();
    var dict: Dict = .empty;
    const written = try writeBlock(
        &rig.state,
        &dict,
        &scratch,
        rig.params,
        rig.tables(),
        source,
        0,
        block_size,
        &target,
        true,
    );
    try testing.expect(written <= target.len);
    var decoded: [max_block_size]u8 = undefined;
    internal.sentinel.fill(&decoded);
    var literals_state: literals.State = .empty;
    var sequences_state: sequences.State = .empty;
    const section = try block.decode(
        target[0..written],
        &decoded,
        0,
        @as(u64, 1) << rig.params.window_log,
        0,
        &.{},
        &literals_state,
        &sequences_state,
        null,
    );
    try testing.expect(section.last_block);
    try testing.expectEqual(written, section.bytes_consumed);
    try testing.expectEqual(block_size, section.bytes_written);
    try testing.expectEqualSlices(u8, source[0..block_size], decoded[0..section.bytes_written]);
    try internal.sentinel.expect(&decoded, section.bytes_written);
}

test "the reps do not advance across a raw or rle block" {
    // RFC 8878 §3.1.1.5 — blocks that are not Compressed_Blocks are
    // skipped; they do not contribute to offset history. The find mutates
    // the reps in place as it emits matches, so a Raw or RLE revert must
    // restore the values captured BEFORE the find (the C's dRepOriginal,
    // zstd_compress.c:4155-4160); a capture after the find restores the
    // advanced values and the revert is a no-op. Found by the encode-side
    // fuzz wave: the next block's repcodes decoded to the wrong distances.
    var rig: Rig = .{ .state = .init, .params = .init(10, 11, 6) };
    var scratch = rig.scratch();
    var dict: Dict = .empty;
    var target: [max_block_size + 64]u8 = undefined;

    // Block one, compressible: the find advances the reps past their
    // start values.
    const phrase = "advance the reps, then bail to raw. ";
    var block_one: [128]u8 = undefined;
    for (&block_one, 0..) |*byte, index| byte.* = phrase[index % phrase.len];
    _ = try writeBlock(
        &rig.state,
        &dict,
        &scratch,
        rig.params,
        rig.tables(),
        &block_one,
        0,
        block_one.len,
        &target,
        false,
    );
    const reps_after_block_one = rig.state.rep;

    // Block two: noise with one planted 6-byte match. The match makes the
    // find emit (and advance the reps), but one match in 256 bytes of noise
    // saves under the minGain margin (256>>6 + 2 = 6), so the entropy
    // attempt bails to Raw.
    var noise: [256]u8 = undefined;
    var rng: std.Random.DefaultPrng = .init(0xBADC0DE);
    rng.random().bytes(&noise);
    fastmem.copy(u8, noise[10..16], "abcdef");
    fastmem.copy(u8, noise[110..116], "abcdef");
    var second: [max_block_size + 64]u8 = undefined;
    internal.sentinel.fill(&second);
    var scratch_two = rig.scratch();
    const written = try writeBlock(
        &rig.state,
        &dict,
        &scratch_two,
        rig.params,
        rig.tables(),
        &noise,
        0,
        noise.len,
        &second,
        true,
    );
    // A Raw block: the header's type bits are 0 (last_block alone), and
    // the bytes are the source verbatim.
    try testing.expectEqual(@as(u8, 1), second[0] & 0b111);
    try testing.expectEqual(noise.len, written - block.block_header_len);

    // The revert: the reps are block one's exit values, not advanced by
    // the match the abandoned attempt emitted. With the capture after the
    // find, the planted match leaves its offset in the history here.
    try testing.expectEqual(reps_after_block_one, rig.state.rep);
}

test "the ladder stores tiny and incompressible blocks raw" {
    // RFC 8878 §3.1.1.2.2 — a Raw_Block holds the bytes verbatim. The C
    // refuses to attempt compression below 7 bytes (`zstd_compress.c:3267`)
    // and keeps the compressed form only past the minGain margin.
    var rig: Rig = .{ .state = .init, .params = .init(10, 11, 6) };
    var tiny: [6]u8 = undefined;
    for (&tiny, 0..) |*byte, index| byte.* = @intCast(index);
    try expectBlockRoundTrip(&rig, &tiny, tiny.len);
    // The block header's type is Raw.
    var target: [64]u8 = undefined;
    var scratch = rig.scratch();
    var dict: Dict = .empty;
    const written = try writeBlock(
        &rig.state,
        &dict,
        &scratch,
        rig.params,
        rig.tables(),
        &tiny,
        0,
        tiny.len,
        &target,
        true,
    );
    try testing.expectEqual(block.BlockType.raw, (try block.parseHeader(&target)).block_type);
    try testing.expectEqual(@as(usize, 3 + 6), written);
}

test "the ladder picks RLE after the first block and Raw for noise" {
    // RFC 8878 §3.1.1.2.3 — "Block_Content ... consists of a single byte,
    // repeated Block_Size times". The first block of a frame is never RLE
    // (the compatibility rule above); a later all-one-value block is, and an
    // incompressible one is
    // Raw.
    var rig: Rig = .{ .state = .init, .params = .init(13, 13, 6) };
    var source: [6 * 1024]u8 = undefined;
    // Block 0: text, so the first block is Compressed and its table entries
    // cannot match the run that follows.
    fill(source[0..512], "the quick brown fox jumps over the lazy dog. ");
    // Block 1: a one-byte run.
    fastmem.set(u8, source[512..1024], 0x41);
    // Block 2: noise.
    var rng: std.Random.DefaultPrng = .init(0xBEEF);
    for (source[1024..5120]) |*byte| byte.* = rng.random().int(u8);
    var scratch = rig.scratch();
    var dict: Dict = .empty;
    var target: [max_block_size + 64]u8 = undefined;
    const first_written = try writeBlock(
        &rig.state,
        &dict,
        &scratch,
        rig.params,
        rig.tables(),
        &source,
        0,
        512,
        &target,
        false,
    );
    const first_header = try block.parseHeader(&target);
    try testing.expectEqual(block.BlockType.compressed, first_header.block_type);
    try testing.expect(first_written < 512);
    // The run: RLE, and the header's Block_Size is the repeat count.
    var second: [max_block_size + 64]u8 = undefined;
    const written = try writeBlock(
        &rig.state,
        &dict,
        &scratch,
        rig.params,
        rig.tables(),
        &source,
        512,
        512,
        &second,
        false,
    );
    const header = try block.parseHeader(&second);
    try testing.expectEqual(block.BlockType.rle, header.block_type);
    try testing.expectEqual(@as(usize, 512), header.block_size);
    try testing.expectEqual(@as(usize, 4), written);
    try testing.expectEqual(@as(u8, 0x41), second[3]);
    // Noise: a Raw block whose size is the block's.
    var noise_target: [max_block_size + 64]u8 = undefined;
    const noise_written = try writeBlock(
        &rig.state,
        &dict,
        &scratch,
        rig.params,
        rig.tables(),
        &source,
        1024,
        4096,
        &noise_target,
        false,
    );
    try testing.expectEqual(block.BlockType.raw, (try block.parseHeader(&noise_target)).block_type);
    try testing.expectEqual(@as(usize, 3 + 4096), noise_written);
}

test "a compressible block is Compressed and decodes back" {
    // RFC 8878 §3.1.1.3 — the Compressed_Block path: literals then
    // sequences, the block header's size the compressed length.
    var rig: Rig = .{ .state = .init, .params = .init(15, 13, 6) };
    var source: [16 * 1024]u8 = undefined;
    const phrase = "the quick brown fox jumps over the lazy dog. ";
    var index: usize = 0;
    while (index < source.len) {
        const chunk = @min(phrase.len, source.len - index);
        fastmem.copy(u8, source[index..][0..chunk], phrase[0..chunk]);
        index += chunk;
    }
    try expectBlockRoundTrip(&rig, &source, source.len);
    // The same block again with a fresh table: the finder's table is
    // per-frame state, and a second scan of the same region is not a shape
    // the one-shot produces.
    var fresh: Rig = .{
        .state = .init,
        .params = rig.params,
    };
    var target: [max_block_size + 64]u8 = undefined;
    var scratch = fresh.scratch();
    var dict: Dict = .empty;
    const written = try writeBlock(
        &fresh.state,
        &dict,
        &scratch,
        fresh.params,
        fresh.tables(),
        &source,
        0,
        source.len,
        &target,
        true,
    );
    const header = try block.parseHeader(&target);
    try testing.expectEqual(block.BlockType.compressed, header.block_type);
    try testing.expect(written < source.len);
}

test "an all-literals block carries the nbSeq == 0 section" {
    // RFC 8878 §3.1.1.3.2.1 — "there are no sequences. The sequence section
    // stops here" (the one-byte section), for a block the finder cannot
    // match: a skew the finder's 4-byte hash misses but the literals'
    // Huffman coding wins on.
    var rig: Rig = .{ .state = .init, .params = .init(15, 13, 6) };
    var source: [4096]u8 = undefined;
    var rng: std.Random.DefaultPrng = .init(0x5CEBE1);
    for (&source) |*byte| {
        const x: u16 = rng.random().int(u8);
        byte.* = @truncate(x * x >> 10);
    }
    try expectBlockRoundTrip(&rig, &source, source.len);
}

test "the checksum funnel folds every block exactly once" {
    // RFC 8878 §3.1.1 — the Content_Checksum is the XXH64 of the decoded
    // bytes, in order. The block layer's fold must agree with the one-shot
    // fold of the whole source, whatever mix of Raw, RLE, and Compressed
    // blocks it emits.
    var rig: Rig = .{ .state = .init, .params = .init(15, 13, 6) };
    var source: [24 * 1024]u8 = undefined;
    for (source[0..8192], 0..) |*byte, index| byte.* = @truncate((index * 7) % 41);
    fastmem.set(u8, source[8192..16384], 0x5a);
    var rng: std.Random.DefaultPrng = .init(0x1234);
    for (source[16384..]) |*byte| byte.* = rng.random().int(u8);
    var target: [max_block_size + 64]u8 = undefined;
    var scratch = rig.scratch();
    var dict: Dict = .empty;
    var offset: usize = 0;
    while (offset < source.len) {
        const size = @min(@as(usize, 8192), source.len - offset);
        _ = try writeBlock(
            &rig.state,
            &dict,
            &scratch,
            rig.params,
            rig.tables(),
            &source,
            offset,
            size,
            &target,
            offset + size == source.len,
        );
        offset += size;
    }
    var expected: xxh64.State = .init;
    expected.update(&source);
    try testing.expectEqual(expected.final(), rig.state.checksum.final());
}
