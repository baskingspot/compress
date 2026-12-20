//! The zstd encoder's one-shot: `compress` writes one frame — the frame
//! header, the block chain, and the XXH64 trailer — into a caller's buffer
//! (`ZSTD_compress`, levels 1 through 19). Nothing is allocated on the codec
//! path; the per-block scratch (the match finder's tables, the optimal
//! parser's state, the literals buffer, and the sequence list) lives in the
//! `Buffer(level)` — on the stack for `compress` (levels whose workspace fits
//! the ~2 MiB budget), caller-owned for `compressBuffered`, or allocated for
//! the call by `compressAlloc`. The source itself is the match history, so
//! no window buffer exists (`decode`'s symmetry).
//!
//! The frame declares its exact Frame_Content_Size in the smallest form
//! (`§3.1.1.1.4`) and always carries the checksum (`§3.1.1`); the window is
//! the smallest power of two covering the source, floor 1 KiB, capped at the
//! level's default-row window (512 KiB for level 1, 1 MiB for level 2, 2 MiB
//! for levels 3-8, 4 MiB for levels 9-16, 8 MiB for levels 17-19), so a
//! source that fits its window
//! is single-segment (`§3.1.1.1.2`).
//!
//! Format: docs/specs/rfc8878-zstd.txt §3.1.1 (the frame), §3.1.1.1
//! (the frame header), §3.1.1.2 (the block chain).

const std = @import("std");
const assert = std.debug.assert;
const mem = std.mem;
const Allocator = mem.Allocator;
const DefaultPrng = std.Random.DefaultPrng;
const testing = std.testing;

const fastmem = @import("fastmem");

const internal = @import("../internal/root.zig");
const block = @import("block.zig");
const block_compress = @import("block_compress.zig");
const common = @import("common.zig");
const writeInt = common.writeInt;
const decode = @import("decode.zig");
const dfast_compress = @import("dfast_compress.zig");
const Dictionary = @import("Dictionary.zig");
const frame = @import("frame.zig");
const golden = @import("golden.zig");
const literals = @import("literals.zig");
const match_compress = @import("match_compress.zig");
const opt_compress = @import("opt_compress.zig");
const sequences = @import("sequences.zig");
const sequences_compress = @import("sequences_compress.zig");
const split_compress = @import("split_compress.zig");

/// The compression levels this encoder implements, named by the CLI scale.
/// The tag is the level number, so `@backingInt` spells the CLI's value.
/// Levels 1-19 are implemented (the fast, dfast, greedy, lazy, lazy2,
/// btlazy2, btopt, btultra, and btultra2 strategies across the four size
/// classes, with the post-sequence block splitter from level 13); 20 and up
/// are not representable.
pub const Level = enum(u8) {
    /// The fast class: `ZSTD_fast`, byte-identical to `zstd -1`.
    @"1" = 1,
    /// The level-2 class: fast in the default, <= 128-KiB, and <= 16-KiB
    /// classes (minMatch 4 in the tiny class) and dfast in the <= 256-KiB
    /// class; byte-identical to `zstd -2` up to the level's 4-MiB job size.
    @"2" = 2,
    /// `ZSTD_dfast`, byte-identical to `zstd -3` up to the 8 MiB job size.
    @"3" = 3,
    /// The level-4 class: dfast in the default and <= 128-KiB classes
    /// (widened to H18/C18), greedy in the <= 256-KiB (row) and <= 16-KiB
    /// (hash chain) classes.
    @"4" = 4,
    /// Level 5: greedy in the default, <= 256-KiB, and <= 128-KiB classes
    /// (row parser), lazy in the <= 16-KiB (hash chain) class.
    @"5" = 5,
    /// Level 6: lazy in the default, <= 256-KiB, and <= 128-KiB classes
    /// (row parser), lazy2 in the <= 16-KiB class.
    @"6" = 6,
    /// Level 7: lazy in the default and <= 256-KiB classes, lazy2 in the
    /// <= 128-KiB and <= 16-KiB classes.
    @"7" = 7,
    /// Level 8: lazy2 at every size class.
    @"8" = 8,
    /// Level 9: lazy2 in the default, <= 256-KiB, and <= 128-KiB classes
    /// (windowLog 22 in the default row), btlazy2 in the <= 16-KiB class.
    @"9" = 9,
    /// Level 10: lazy2 in the default, <= 256-KiB, and <= 128-KiB classes
    /// (H22 in the default row), btlazy2 in the <= 16-KiB class.
    @"10" = 10,
    /// Level 11: lazy2 in the default class, btlazy2 in the <= 256-KiB and
    /// <= 128-KiB classes, and the btopt optimal parser in the <= 16-KiB
    /// class (`clevels.h`).
    @"11" = 11,
    /// Level 12: lazy2 in the default class (H23), btlazy2 in the
    /// <= 256-KiB and <= 128-KiB classes (C19 in the <= 256-KiB row), and
    /// btopt with minMatch 3 (the HC3 table) in the <= 16-KiB class.
    @"12" = 12,
    /// Level 13: btlazy2 in the default class (C22/H22), btopt in the
    /// <= 256-KiB and <= 128-KiB classes (with the post-sequence block
    /// splitter above 64 KiB), and btultra in the <= 16-KiB class.
    @"13" = 13,
    /// Level 14: btlazy2 in the default class (C22/H23), btopt with
    /// minMatch 3 in the <= 256-KiB and <= 128-KiB classes, and btultra in
    /// the <= 16-KiB class.
    @"14" = 14,
    /// Level 15: btlazy2 in the default class (C23/H23), btopt with
    /// minMatch 3 in the <= 256-KiB and <= 128-KiB classes, and btultra in
    /// the <= 16-KiB class.
    @"15" = 15,
    /// Level 16: btopt in the default class (W22 C22 H22), btultra in the
    /// <= 256-KiB and <= 128-KiB classes, and btultra2 in the <= 16-KiB
    /// class.
    @"16" = 16,
    /// Level 17: btopt in the default class (W23 C23 H22 L4), btultra in
    /// the <= 256-KiB and <= 128-KiB classes, and btultra2 in the <= 16-KiB
    /// class.
    @"17" = 17,
    /// Level 18: btultra in the default class (W23 C23 H22 L3), btultra2 in
    /// the <= 256-KiB and <= 16-KiB classes, and btultra in the <= 128-KiB
    /// class.
    @"18" = 18,
    /// Level 19: btultra2 in every size class (default W23 C24 H22; the
    /// 1<<24-entry chain table is the largest finder table).
    @"19" = 19,

    /// The level for a CLI-scale number, or `null` when this encoder does not
    /// implement it. Use this at a boundary where the number comes from
    /// outside the type system; a literal needs no conversion.
    pub fn fromInt(number: u8) ?Level {
        return std.enums.fromInt(Level, number);
    }
};

/// `compress`'s options.
// ast-grep-ignore: public-struct-field-default -- options bag: call sites override one knob
pub const Options = struct {
    /// The compression level. Only the levels in `Level` are representable.
    level: Level = .@"1",
    /// The dictionary the frame is compressed against (`§5`): its tables seed
    /// the frame's entropy state (with `ZSTD_loadCEntropy`'s promotions) and
    /// its content is the match region's virtual past. The frame names the
    /// dictionary's ID in its header (`§3.1.1.1.1.6`). `null` is a
    /// no-dictionary frame.
    dict: ?*const Dictionary = null,
};

/// Everything `compress` reports.
pub const Error = error{
    /// `target` cannot hold the frame. Its contents are then unspecified.
    BufferTooSmall,
    /// The level's workspace is too large for `compress`'s stack form (levels
    /// 4-19): use `compressBuffered` or `compressAlloc`.
    BufferRequired,
    /// A dictionary was supplied at a level whose dictionary path has not
    /// landed (levels 4-19); levels 1-3 support dictionaries. The frame is
    /// refused rather than silently diverging from `zstd -D`.
    DictionaryUnsupported,
};

/// `compressBuffered`'s error set: the buffer is supplied, so
/// `BufferRequired` cannot happen.
pub const BufferedError = error{
    BufferTooSmall,
    DictionaryUnsupported,
};

/// `compressAlloc`'s error set: `BufferedError` plus the buffer allocation.
pub const AllocError = error{
    BufferTooSmall,
    DictionaryUnsupported,
    OutOfMemory,
};

/// The one-shot's heavy per-block arrays, sized for a level capacity: the
/// literals buffer, the sequence list, and the match finder's position
/// tables for the worst frame any level <= `max_level` can run (dictionary
/// attach widths included), plus the optimal parser's state and HC3 table
/// when the capacity reaches levels 11-19; from level 16 the finder tables
/// share one pool. The capacity is comptime, so a
/// buffer cannot disagree with the largest level it serves; a runtime
/// `options.level` must be <= `max_level` (a documented precondition,
/// asserted in debug builds). `compress` puts one on the stack for levels
/// 1-3 (at most 1.375 MiB); `compressBuffered` takes a pointer to one the
/// caller owns.
pub fn Buffer(comptime max_level: Level) type {
    const capacity = block_compress.tableCapacity(@backingInt(max_level));
    const OptStorage = if (@backingInt(max_level) >= 11) opt_compress.State else struct {};
    const Hash3Storage = [block_compress.hash3Capacity(@backingInt(max_level))]u32;
    // From level 13 on, the row matcher's tag table overlays the chain/btree
    // small table: a frame runs one strategy, so no block ever uses both,
    // and the overlay keeps the level-15 capacity at 64 MiB of tables
    // rather than 72 MiB (the arrow serves level 12's row table too).
    const overlay_tag = @backingInt(max_level) >= 13;
    const small_words = if (overlay_tag)
        @max(capacity.small_entries, capacity.tag_entries / @sizeOf(u32))
    else
        capacity.small_entries;
    // From level 16 on the finder tables share one pool (a frame runs one
    // strategy, so no level needs the long and small tables at their
    // independent maxima at once): level 15's 1<<24-word sum and level 19's
    // 1<<22 + 1<<24 sum, whichever is larger.
    const use_pool = capacity.pool_words > 0;
    const LongStorage = if (use_pool) [0]u32 else [capacity.long_entries]u32;
    const SmallStorage = if (use_pool) [0]u32 else [small_words]u32;
    const TagStorage = if (use_pool or overlay_tag) [0]u8 else [capacity.tag_entries]u8;
    const PoolStorage = if (use_pool) [capacity.pool_words]u32 else [0]u32;
    return struct {
        literals: [block_compress.max_block_size]u8 = undefined,
        sequences: [block_compress.max_sequences]sequences_compress.Sequence = undefined,
        long_table: LongStorage = undefined,
        small_table: SmallStorage = undefined,
        tag_table: TagStorage = undefined,
        table_pool: PoolStorage = undefined,
        /// The optimal parser's state, present only for a buffer whose
        /// capacity reaches levels 11-19 (zero-sized below): the price and
        /// match tables.
        opt_state: OptStorage = undefined,
        /// The optimal parser's HC3 table (`minMatch == 3`): 1 << 14 entries
        /// for levels 11-13, 1 << 17 from level 14 (zero-sized below 11).
        hash3_table: Hash3Storage = undefined,

        const Self = @This();

        /// The optimal parser's state pointer, or null when this buffer's
        /// capacity is below levels 11-19.
        fn optState(self: *Self) ?*opt_compress.State {
            if (comptime @backingInt(max_level) >= 11) return &self.opt_state;
            return null;
        }

        /// The row matcher's tag bytes: the separate field below level 13,
        /// the overlaid small-table storage from 13 on.
        fn tagTable(self: *Self) []u8 {
            if (comptime use_pool) return &.{};
            if (overlay_tag) {
                const bytes: [*]u8 = @ptrCast(&self.small_table);
                return bytes[0..@sizeOf(@TypeOf(self.small_table))];
            }
            return &self.tag_table;
        }

        /// The finder's live table slices for one frame's parameters: the
        /// separate fields below level 16, carved from the shared pool from
        /// 16 on (long first, then the small table or the tag bytes).
        fn sliceTables(
            self: *Self,
            lengths: block_compress.TableLengths,
        ) block_compress.Tables {
            if (comptime use_pool) {
                assert(lengths.long <= capacity.long_entries);
                assert(lengths.small <= capacity.small_entries);
                assert(lengths.tag <= capacity.tag_entries);
                assert(lengths.long + lengths.small <= self.table_pool.len);
                const long = self.table_pool[0..lengths.long];
                const small: []u32 = if (lengths.small > 0)
                    self.table_pool[lengths.long..][0..lengths.small]
                else
                    &.{};
                const tag: []u8 = if (lengths.tag > 0) blk: {
                    const bytes: [*]u8 = @ptrCast(&self.table_pool);
                    const offset = lengths.long * @sizeOf(u32);
                    assert(offset + lengths.tag <= self.table_pool.len * @sizeOf(u32));
                    break :blk bytes[offset..][0..lengths.tag];
                } else &.{};
                return .{ .long = long, .small = small, .tag = tag };
            }
            assert(lengths.long <= self.long_table.len);
            assert(lengths.small <= self.small_table.len);
            const tag_all = self.tagTable();
            assert(lengths.tag <= tag_all.len);
            return .{
                .long = self.long_table[0..lengths.long],
                .small = if (lengths.small > 0)
                    self.small_table[0..lengths.small]
                else
                    &.{},
                .tag = if (lengths.tag > 0) tag_all[0..lengths.tag] else &.{},
            };
        }
    };
}

/// `Buffer(.@"1")`: the default level-1 capacity, about 768 KiB.
pub const DefaultBuffer = Buffer(.@"1");

/// `ZSTDMT_JOBSIZE_MIN` (`zstdmt_compress.h:33`): a source at or below it
/// never enters the multithreaded path, so the CLI's file form reads it in
/// `ZSTD_CStreamInSize` chunks instead of job-sized ones.
const zstdmt_jobsize_min = 512 * 1024;

/// The largest frame `compress` can write for a `source_len`-byte source:
/// the 18-byte header cap (the 14 no-dictionary bytes plus the 4-byte
/// Dictionary_ID field, `§3.1.1.1.1.6`), 3 bytes per block, the source
/// itself, and the 4-byte checksum. Always inside the C's
/// `ZSTD_COMPRESSBOUND` (`zstd.h`).
pub fn maxCompressedLength(source_len: usize) usize {
    return source_len + 3 * (source_len / block_compress.max_block_size + 1) + 22;
}

/// Compress `source` into `target` as one Zstandard frame and return the
/// frame's length.
///
/// The frame declares its exact Frame_Content_Size in the smallest form
/// (`§3.1.1.1.4`) and always carries the XXH64 Content_Checksum
/// (`§3.1.1`). The window is the smallest power of two covering the source,
/// floor 1 KiB, capped at the level's default-row window (512 KiB at level
/// 1, 1 MiB at level 2, 2 MiB at level 3, `§3.1.1.1.2`); a source that fits
/// its window is single-segment, and a larger one declares the cap. The
/// output is deterministic: the same source and options produce the same
/// bytes.
///
/// `target` must be at least `maxCompressedLength(source.len)`; a smaller
/// one can still work when the source compresses, and otherwise fails with
/// `error.BufferTooSmall` before writing past `target`. On success only the
/// first `n` bytes are the frame: an abandoned entropy attempt leaves
/// scratch bytes past `n`, so do not assume `target[n..]` was untouched.
/// `target`'s contents are unspecified after a failure. Nothing is allocated.
///
/// The stack form keeps the level's `Buffer` on the stack only while it fits
/// the documented ~2 MiB budget (levels 1-3); a level whose workspace is
/// larger (4-19) returns `error.BufferRequired` — use `compressBuffered` or
/// `compressAlloc`. A dictionary at a level whose dictionary path has not
/// landed (4-19) returns `error.DictionaryUnsupported`.
pub fn compress(source: []const u8, target: []u8, options: Options) Error!usize {
    // The convenience form: the heavy per-block arrays ride this frame, so
    // give encoding threads 2 MiB or more of stack (the README's figure).
    // `compressBuffered` is the same encoder over a caller-owned `Buffer`.
    return switch (options.level) {
        .@"1" => compressStack(.@"1", source, target, options),
        .@"2" => compressStack(.@"2", source, target, options),
        .@"3" => compressStack(.@"3", source, target, options),
        // The level-4 buffer is about 2.75 MiB, past the ~2 MiB stack
        // budget: the safer buffered/allocating forms are required. Levels
        // 11-19's buffers are about 21.8, 42.8, 48.8, 49.3, 65.3, 65.3,
        // 65.3, 65.3, and 81.3 MiB.
        .@"4",
        .@"5",
        .@"6",
        .@"7",
        .@"8",
        .@"9",
        .@"10",
        .@"11",
        .@"12",
        .@"13",
        .@"14",
        .@"15",
        .@"16",
        .@"17",
        .@"18",
        .@"19",
        => error.BufferRequired,
    };
}

/// One level's stack-form frame: the `Buffer(max_level)` local and the shared
/// encoder body. Kept out of line so each level's frame carries only its own
/// buffer size.
noinline fn compressStack(
    comptime max_level: Level,
    source: []const u8,
    target: []u8,
    options: Options,
) Error!usize {
    var buffer: Buffer(max_level) = .{};
    return compressBuffered(max_level, source, target, &buffer, options);
}

/// `compress` over a caller-owned `Buffer(max_level)` instead of the stack:
/// the literals buffer, the sequence list, and the match finder's tables live
/// in `buffer`, so this form needs only the entropy writers' KiB-scale
/// scratch of thread stack (about 64 KiB). The buffer serves any runtime
/// `options.level <= max_level` (a documented precondition; debug builds
/// assert it); its table region is sized for the worst tables among levels
/// <= `max_level`, dictionary-attach widths included. The frame is the same,
/// byte for byte; `buffer`'s contents are unspecified after the call.
pub fn compressBuffered(
    comptime max_level: Level,
    source: []const u8,
    target: []u8,
    buffer: *Buffer(max_level),
    options: Options,
) BufferedError!usize {
    assert(@backingInt(options.level) <= @backingInt(max_level));
    const level: u8 = @backingInt(options.level);
    if (options.dict != null and level >= 4) return error.DictionaryUnsupported;
    // The dictionary's shape: which scan the frame runs and how its
    // parameters are sized (the C's `ZSTD_shouldAttachDict` switch,
    // `zstd_compress.c:2309-2323`). An empty content attaches nothing and
    // matches nothing, but the frame still names the dictionary and seeds
    // its entropy state — the C's `cdictLen == 0` carve-out. The CDict's own
    // parameters carry the strategy: a level-2 dictionary whose file size
    // lands in the dfast class runs dfast regardless of the source class.
    var dict: block_compress.Dict = .empty;
    const params: match_compress.Params = if (options.dict) |d| p: {
        if (d.content.len == 0) break :p .forSource(level, source.len);
        const dict_params = d.matchParams(level);
        if (source.len <= match_compress.attachCutoff(dict_params.strategy)) {
            dict = .{
                .content = d.content,
                .table = if (dict_params.strategy == .fast) d.fastView(level) else null,
                .dfast = if (dict_params.strategy == .dfast) d.dfastView(level) else null,
                .window_size = 0,
                .frame_start = 0,
                .low_limit = d.content.len,
                .dict_limit = d.content.len,
                .valid = true,
            };
            break :p match_compress.forSourceAttached(level, source.len, dict_params);
        }
        // The copy path: the frame's own tables start as the dictionary's
        // (`copyDictTable`/`copyDictTables` below), and the content runs as
        // the window's extDict, whose addressable span the block loop's
        // arithmetic narrows as the output grows.
        dict = .{
            .content = d.content,
            .table = null,
            .dfast = null,
            .window_size = 0,
            .frame_start = 0,
            .low_limit = 0,
            .dict_limit = d.content.len,
            .valid = true,
        };
        break :p match_compress.forSourceCopied(level, source.len, d.source_len, dict_params);
    } else .forSource(level, source.len);
    const window_size: usize = @as(usize, 1) << @intCast(params.window_log);
    dict.window_size = window_size;
    var cursor = try writeFrameHeader(source.len, params, options.dict, target);
    var state: block_compress.State = .init;
    if (buffer.optState()) |opt| {
        opt_compress.init(opt, &buffer.hash3_table);
        state.opt = opt;
        state.opt_hash3 = &buffer.hash3_table;
    }
    if (options.dict) |d| block_compress.seedFromDict(&state, d);
    // The finder's tables hold frame offsets and start zeroed; only the
    // ladder's chosen widths are touched, as the C zeroes its allocated table
    // width at reset. The copy path instead starts from the dictionary's own
    // tables, tags stripped (`ZSTD_copyCDictTableIntoCCtx`): their entries are
    // the content's positions, and the scan writes the frame's over them.
    const lengths = block_compress.tableLengths(params);
    const tables = buffer.sliceTables(lengths);
    if (dict.content.len > 0 and dict.table == null and dict.dfast == null) {
        const d = options.dict.?;
        if (params.strategy == .dfast) {
            dfast_compress.copyDictTables(tables.long, tables.small, d.dfastView(level));
        } else {
            match_compress.copyDictTable(tables.long, d.fastView(level));
        }
    } else {
        fastmem.set(u32, tables.long, 0);
        if (tables.small.len > 0) fastmem.set(u32, tables.small, 0);
        if (tables.tag.len > 0) fastmem.set(u8, tables.tag, 0);
    }
    if (source.len == 0) {
        // `§3.1.1.2` — "Each frame must have at least 1 block": the empty
        // input is one raw 0-size Last_Block, the CLI's 13-byte empty frame.
        if (target.len - cursor < block.block_header_len) return error.BufferTooSmall;
        writeInt(u24, target[cursor..][0..block.block_header_len], 1);
        cursor += block.block_header_len;
    } else {
        var blocks: block_compress.Scratch = .{
            .literals = &buffer.literals,
            .sequences = &buffer.sequences,
        };
        const block_size = block_compress.blockSize(params);
        assert(block_size <= block_compress.max_block_size);
        const header_len = cursor;
        // The C's `savings` (`zstd_compress.c:4602,4837`): the frame's input
        // consumed minus its output produced, the header counted with the
        // first block. It is the pre-splitter's gate (only the dfast level
        // splits; see `split_compress`).
        var savings: i64 = 0;
        // The finder's table holds positions relative to `base`, and `find`
        // sees `source[base..]`. The base slides when the block start drifts
        // a whole window past it — the Writer's `compact` condition — so no
        // position ever exceeds the window plus one block, and a source over
        // 4 GiB cannot overflow the table's `u32` entries (the C's own
        // window rebase, `ZSTD_window_correctOverflow`, on its one-shot
        // path). The emitted offsets are differences, so the slide changes
        // no byte of the frame.
        var base: usize = 0;
        var offset: usize = 0;
        // The CLI's file form reaches `ZSTD_compress_frameChunk` in chunks,
        // and the pre-splitter's `remaining` is the chunk's, not the frame's
        // (`ZSTD_optimalBlockSize`'s `srcSize` gate). A source at or below
        // `ZSTDMT_JOBSIZE_MIN` (512 KB) runs the single-thread path, whose
        // chunks are `ZSTD_CStreamInSize` = 128 KB (`fileio.c`'s read pool);
        // a larger one runs the multithreaded path even with one job, and
        // that path compresses each job in chunks of `4 * ZSTD_BLOCKSIZE_MAX`
        // = 512 KB (`zstdmt_compress.c:765`). Both agree with the library
        // one-shot whenever no split fires, and the pin is the CLI's file
        // form.
        const chunk_size = if (source.len <= zstdmt_jobsize_min)
            block_compress.max_block_size
        else
            4 * block_compress.max_block_size;
        while (offset < source.len) {
            const chunk_end = @min(offset + chunk_size, source.len);
            while (offset < chunk_end) {
                const size = split_compress.optimalBlockSize(
                    params.strategy,
                    source[base..],
                    offset - base,
                    chunk_end - offset,
                    block_size,
                    savings,
                );
                // The optimal parser's binary tree and HC3 tables use
                // virtual positions whose low bits index the tree's nodes; an
                // arbitrary slide would move every node's slot. The C keeps
                // the full frame's indices and only renumbers at its overflow
                // correction (`ZSTD_window_correctOverflow`, a multiple of the
                // strategy's cycle size), so the one-shot keeps `base` fixed
                // for the optimal strategies until the 1 GiB safety ceiling and
                // slides by a cycle-aligned amount there. Fast/dfast/lazy
                // finders hold plain positions and keep the window-sized
                // slide.
                const is_opt = @backingInt(params.strategy) >=
                    @backingInt(common.Strategy.btopt);
                const slide_span: usize = if (is_opt) @as(usize, 1) << 30 else window_size;
                if (offset - base > slide_span) {
                    var slide = offset - base - slide_span;
                    if (is_opt) {
                        const cycle: usize = @as(usize, 1) << @intCast(params.chain_log - 1);
                        slide = (slide + cycle - 1) & ~(cycle - 1);
                        if (slide > offset - base) slide = offset - base;
                    }
                    base += slide;
                    block_compress.rebaseFrame(&state, tables, params, slide);
                }
                const written = try block_compress.writeBlock(
                    &state,
                    &dict,
                    &blocks,
                    params,
                    tables,
                    source[base..],
                    offset - base,
                    size,
                    target[cursor..],
                    offset + size == source.len,
                );
                cursor += written;
                savings += @as(i64, @intCast(size)) -
                    @as(i64, @intCast(written + if (offset == 0) header_len else 0));
                offset += size;
            }
        }
    }
    // `§3.1.1` — "The low 4 bytes of the checksum are stored in
    // little-endian format": the XXH64 of the decoded bytes, seed zero.
    if (target.len - cursor < frame.checksum_len) return error.BufferTooSmall;
    writeInt(u32, target[cursor..][0..frame.checksum_len], state.checksum.final());
    cursor += frame.checksum_len;
    return cursor;
}

/// Compress `source` into `target` with the level's `Buffer` allocated from
/// `allocator` for the call and freed before returning. Works for every
/// implemented level; a failed allocation is `error.OutOfMemory` before any
/// frame byte is written. The frame is the same the other two forms write,
/// byte for byte.
pub fn compressAlloc(
    allocator: Allocator,
    source: []const u8,
    target: []u8,
    options: Options,
) AllocError!usize {
    return switch (options.level) {
        .@"1" => compressAllocLevel(.@"1", allocator, source, target, options),
        .@"2" => compressAllocLevel(.@"2", allocator, source, target, options),
        .@"3" => compressAllocLevel(.@"3", allocator, source, target, options),
        .@"4" => compressAllocLevel(.@"4", allocator, source, target, options),
        .@"5" => compressAllocLevel(.@"5", allocator, source, target, options),
        .@"6" => compressAllocLevel(.@"6", allocator, source, target, options),
        .@"7" => compressAllocLevel(.@"7", allocator, source, target, options),
        .@"8" => compressAllocLevel(.@"8", allocator, source, target, options),
        .@"9" => compressAllocLevel(.@"9", allocator, source, target, options),
        .@"10" => compressAllocLevel(.@"10", allocator, source, target, options),
        .@"11" => compressAllocLevel(.@"11", allocator, source, target, options),
        .@"12" => compressAllocLevel(.@"12", allocator, source, target, options),
        .@"13" => compressAllocLevel(.@"13", allocator, source, target, options),
        .@"14" => compressAllocLevel(.@"14", allocator, source, target, options),
        .@"15" => compressAllocLevel(.@"15", allocator, source, target, options),
        .@"16" => compressAllocLevel(.@"16", allocator, source, target, options),
        .@"17" => compressAllocLevel(.@"17", allocator, source, target, options),
        .@"18" => compressAllocLevel(.@"18", allocator, source, target, options),
        .@"19" => compressAllocLevel(.@"19", allocator, source, target, options),
    };
}

/// One level's `compressAlloc` arm: allocate the level's `Buffer`, run the
/// buffered encoder, free.
fn compressAllocLevel(
    comptime max_level: Level,
    allocator: Allocator,
    source: []const u8,
    target: []u8,
    options: Options,
) AllocError!usize {
    const buffer = try allocator.create(Buffer(max_level));
    defer allocator.destroy(buffer);
    return compressBuffered(max_level, source, target, buffer, options);
}

/// `ZSTD_writeFrameHeader` (`zstd_compress.c:4695-4749`): the Magic_Number,
/// the descriptor, the Window_Descriptor (only when the frame is not
/// single-segment), the Dictionary_ID in its smallest 1/2/4-byte form
/// (`§3.1.1.1.1.6`; nothing when the dictionary has no ID), and the exact
/// Frame_Content_Size in its smallest form. The checksum flag is always set.
fn writeFrameHeader(
    source_len: usize,
    params: match_compress.Params,
    dict: ?*const Dictionary,
    target: []u8,
) error{BufferTooSmall}!usize {
    if (target.len < frame_header_len_max) return error.BufferTooSmall;
    const window_size: u64 = @as(u64, 1) << params.window_log;
    // `§3.1.1.1.1.2` — "Single_Segment_Flag ... In this case, Window_Size is
    // Frame_Content_Size": set exactly when the source fits the window.
    const single_segment = window_size >= source_len;
    const dict_id: u32 = if (dict) |d| d.id else 0;
    // `dictIDSizeCodeLength = (dictID>0) + (dictID>=256) + (dictID>=65536)`.
    const dict_id_code: u2 = @intFromBool(dict_id > 0) +
        @as(u2, @intFromBool(dict_id >= 256)) +
        @as(u2, @intFromBool(dict_id >= 65536));
    var fcs_code: u2 = 0;
    if (source_len >= 256) fcs_code += 1;
    if (source_len >= 65536 + 256) fcs_code += 1;
    if (source_len >= 0xffff_ffff) fcs_code += 1;
    var cursor: usize = 0;
    writeInt(u32, target[0..frame.magic_len], frame.magic);
    cursor += frame.magic_len;
    const descriptor: u8 = (@as(u8, fcs_code) << 6) |
        (@as(u8, @intFromBool(single_segment)) << 5) |
        (@as(u8, dict_id_code)) |
        frame.descriptor_checksum;
    target[cursor] = descriptor;
    cursor += 1;
    if (!single_segment) {
        // The C writes `(windowLog - 10) << 3`: the exponent in the high
        // five bits, mantissa 0 (`zstd_compress.c:4705,4722`).
        target[cursor] = frame.window.descriptor(params.window_log);
        cursor += 1;
    }
    switch (dict_id_code) {
        0 => {},
        1 => {
            target[cursor] = @truncate(dict_id);
            cursor += 1;
        },
        2 => {
            writeInt(u16, target[cursor..][0..2], @truncate(dict_id));
            cursor += 2;
        },
        else => {
            writeInt(u32, target[cursor..][0..4], dict_id);
            cursor += 4;
        },
    }
    switch (fcs_code) {
        // `§3.1.1.1.1.1` — "When Frame_Content_Size_Flag is 0,
        // FCS_Field_Size depends on Single_Segment_Flag: if
        // Single_Segment_Flag is set, FCS_Field_Size is 1": a source under
        // 256 bytes always fits its window.
        0 => {
            assert(single_segment);
            target[cursor] = @intCast(source_len);
            cursor += 1;
        },
        // "When FCS_Field_Size is 2, the offset of 256 is added"
        // (`§3.1.1.1.4`).
        1 => {
            writeInt(u16, target[cursor..][0..2], @intCast(source_len - 256));
            cursor += 2;
        },
        2 => {
            writeInt(u32, target[cursor..][0..4], @intCast(source_len));
            cursor += 4;
        },
        else => {
            writeInt(u64, target[cursor..][0..8], source_len);
            cursor += 8;
        },
    }
    assert(cursor <= frame_header_len_max);
    return cursor;
}

/// `ZSTD_FRAMEHEADERSIZE_MAX` (`zstd_compress.c:4695`): the magic, the
/// descriptor, the Window_Descriptor, the 4-byte Dictionary_ID form, and the
/// 8-byte Frame_Content_Size form. `writeFrameHeader` gates on it, as the C
/// does on `ZSTD_FRAMEHEADERSIZE_MAX`.
pub const frame_header_len_max = frame.magic_len + 1 + 1 + 4 + 8;

// ---------------------------------------------------------------------------
// Tests. Spec: docs/specs/rfc8878-zstd.txt §3.1.1 (the frame and
// its checksum), §3.1.1.1 (the header's forms), §3.1.1.2 (the block chain),
// §3.1.1.4 (offsets and the window). Every frame is decoded back through
// the landed one-shot decoder and its bytes past the decoded length checked;
// the CLI v1.5.7 verdicts on the recorded fixtures are in `golden.zig`.
// ---------------------------------------------------------------------------

/// A parsed dictionary on the heap: a `Dictionary` is about 1.3 MiB and
/// `Dictionary.parse`'s own debug frame holds four copies of it (~5.1 MiB),
/// so tests keep values off the stack. The caller destroys the value through
/// `testing.allocator`.
fn parseDictionary(source: []const u8) !*Dictionary {
    const dict = try testing.allocator.create(Dictionary);
    errdefer testing.allocator.destroy(dict);
    dict.* = try Dictionary.parse(source);
    return dict;
}

/// `parseDictionary` for §5's raw-content form.
fn initRawDictionary(content: []const u8) !*Dictionary {
    const dict = try testing.allocator.create(Dictionary);
    dict.* = Dictionary.initRaw(content);
    return dict;
}

/// Compress `source` against `dict` and decode it back through the landed
/// one-shot with the same dictionary, sentinel-checked (`§5`'s tables seed
/// the decoder, so a frame this package's decoder rejects is malformed whatever the
/// CLI says). Returns the frame's length.
fn expectDictRoundTrip(dict: *const Dictionary, source: []const u8) !usize {
    const frame_buffer = try testing.allocator.alloc(u8, maxCompressedLength(source.len));
    defer testing.allocator.free(frame_buffer);
    const written = try compress(source, frame_buffer, .{ .level = .@"1", .dict = dict });
    try testing.expect(written <= frame_buffer.len);
    const plain = try testing.allocator.alloc(u8, source.len);
    defer testing.allocator.free(plain);
    internal.sentinel.fill(plain);
    const decoded = try decode.decompress(frame_buffer[0..written], plain, dict);
    try testing.expectEqual(source.len, decoded);
    try testing.expectEqualSlices(u8, source, plain[0..decoded]);
    try internal.sentinel.expect(plain, decoded);
    return written;
}

/// The first Compressed_Block's sections of a frame (`§3.1.1.2`): the
/// literals block type and the three sequence modes, for the byte-class pins.
const FirstBlock = struct {
    literals_type: literals.BlockType,
    modes: sequences.Modes,
};

/// Walk to the frame's first Compressed_Block and read its section headers.
fn firstBlock(frame_bytes: []const u8, frame_len: usize) !FirstBlock {
    const header = try frame.parseHeader(frame_bytes[frame.magic_len..frame_len]);
    var cursor = frame.magic_len + header.bytes_consumed;
    while (true) {
        const block_header = try block.parseHeader(frame_bytes[cursor..frame_len]);
        cursor += block.block_header_len;
        const content = frame_bytes[cursor..][0..block.contentLength(block_header)];
        if (block_header.block_type == .compressed) {
            const literals_header = try literals.parseHeader(content);
            // The sequences section follows the literals section's own
            // content (`§3.1.1.3.1.1`): the regenerated size for Raw, the
            // one content byte for RLE, the Compressed_Size for the
            // compressed family.
            const literals_len = switch (literals_header.block_type) {
                .raw => literals_header.header_len + literals_header.regenerated_size,
                .rle => literals_header.header_len + 1,
                .compressed, .treeless => literals_header.header_len +
                    literals_header.compressed_size,
            };
            const sequences_header = try sequences.parseHeader(content[literals_len..]);
            return .{
                .literals_type = literals_header.block_type,
                .modes = sequences_header.modes.?,
            };
        }
        cursor += content.len;
    }
}

/// Compress `source` into a fresh bound-sized target and decode it back
/// through the landed one-shot, with the sentinel overrun check. Returns the
/// frame's length.
fn expectRoundTrip(source: []const u8) !usize {
    const frame_buffer = try testing.allocator.alloc(u8, maxCompressedLength(source.len));
    defer testing.allocator.free(frame_buffer);
    const written = try compress(source, frame_buffer, .{});
    try testing.expect(written <= frame_buffer.len);
    const plain = try testing.allocator.alloc(u8, source.len);
    defer testing.allocator.free(plain);
    internal.sentinel.fill(plain);
    const decoded = try decode.decompress(frame_buffer[0..written], plain, null);
    try testing.expectEqual(source.len, decoded);
    try testing.expectEqualSlices(u8, source, plain[0..decoded]);
    try internal.sentinel.expect(plain, decoded);
    return written;
}

test "compress round-trips through the landed decoder" {
    // RFC 8878 §3.1.1 — the frame's decoded output is the source, byte for
    // byte, over every shape and across the parameter ladder's classes: the
    // tiny classes (1 KB and 16 KB windows), the 128-KB and 256-KB classes,
    // and the windowed path above 512 KB.
    var source: [600 * 1024]u8 = undefined;
    const sizes = [_]usize{
        0,      1,      6,      7,      8,      31,     32,     100,
        255,    256,    1024,   4096,   16384,  32768,  65536,  131071,
        131072, 131073, 200000, 262144, 300000, 524288, 524289, 600 * 1024,
    };
    for ([_]golden.Shape{ .text, .rle, .random, .skewlit }) |shape| {
        for (sizes) |size| {
            golden.fillShape(shape, source[0..size]);
            _ = try expectRoundTrip(source[0..size]);
        }
    }
    // The remaining shapes at the ladder's class boundaries.
    for ([_]golden.Shape{ .html, .mixed, .words, .zeros }) |shape| {
        for ([_]usize{ 100, 4096, 65536, 131072, 300000 }) |size| {
            golden.fillShape(shape, source[0..size]);
            _ = try expectRoundTrip(source[0..size]);
        }
    }
}

test "the frame header declares the exact size and the ladder's window" {
    // RFC 8878 §3.1.1.1.1 (the descriptor), §3.1.1.1.2 (the window),
    // §3.1.1.1.4 (the size forms): the exact Frame_Content_Size in its
    // smallest form, single-segment exactly when the source fits the
    // window, and the C's window ladder `min(19, nextPow2(size))` floor 10.
    var source: [600 * 1024]u8 = undefined;
    golden.fillShape(.text, &source);
    const target = try testing.allocator.alloc(u8, maxCompressedLength(source.len));
    defer testing.allocator.free(target);
    const cases = [_]struct { size: usize, descriptor: u8, window_log: u6 }{
        .{ .size = 0, .descriptor = 0x24, .window_log = 10 },
        .{ .size = 1, .descriptor = 0x24, .window_log = 10 },
        .{ .size = 100, .descriptor = 0x24, .window_log = 10 },
        .{ .size = 255, .descriptor = 0x24, .window_log = 10 },
        .{ .size = 256, .descriptor = 0x64, .window_log = 10 },
        .{ .size = 1024, .descriptor = 0x64, .window_log = 10 },
        .{ .size = 1025, .descriptor = 0x64, .window_log = 11 },
        .{ .size = 4096, .descriptor = 0x64, .window_log = 12 },
        .{ .size = 16384, .descriptor = 0x64, .window_log = 14 },
        .{ .size = 32768, .descriptor = 0x64, .window_log = 15 },
        .{ .size = 65536, .descriptor = 0x64, .window_log = 16 },
        .{ .size = 65536 + 256, .descriptor = 0xa4, .window_log = 17 },
        .{ .size = 131072, .descriptor = 0xa4, .window_log = 17 },
        .{ .size = 131073, .descriptor = 0xa4, .window_log = 18 },
        .{ .size = 262144, .descriptor = 0xa4, .window_log = 18 },
        .{ .size = 262145, .descriptor = 0xa4, .window_log = 19 },
        .{ .size = 524288, .descriptor = 0xa4, .window_log = 19 },
        // Above the window: windowed, descriptor 0x84 (checksum and the
        // 4-byte FCS form), a 512 KiB window.
        .{ .size = 524289, .descriptor = 0x84, .window_log = 19 },
        .{ .size = 600 * 1024, .descriptor = 0x84, .window_log = 19 },
    };
    for (cases) |case| {
        const written = try compress(source[0..case.size], target, .{});
        const header = try frame.parseHeader(target[frame.magic_len..][0..written]);
        try testing.expectEqual(case.descriptor, header.descriptor);
        try testing.expectEqual(@as(?u64, case.size), header.content_size);
        // `§3.1.1.1.1.2` — "In this case, Window_Size is Frame_Content_Size":
        // a single-segment frame's window is its size, not the descriptor's
        // window log.
        const expected_window: u64 = if (header.descriptor & frame.descriptor_single_segment != 0)
            case.size
        else
            @as(u64, 1) << case.window_log;
        try testing.expectEqual(expected_window, header.window_size);
        try testing.expect(header.checksum);
        // The window descriptor's exponent, when the frame carries one.
        if (header.descriptor & frame.descriptor_single_segment == 0) {
            const window_byte = target[frame.magic_len + 1];
            try testing.expectEqual(
                @as(u8, case.window_log - 10) << 3,
                window_byte,
            );
        }
    }
}

test "the empty frame is the CLI's 13 bytes" {
    // RFC 8878 §3.1.1.2 — a frame with no input is one raw 0-size
    // Last_Block; the CLI v1.5.7 writes exactly these 13 bytes for empty
    // input (verified with `printf '' | zstd -1 | xxd`).
    var target: [64]u8 = undefined;
    const written = try compress(&.{}, &target, .{});
    try testing.expectEqual(@as(usize, 13), written);
    try testing.expectEqualSlices(
        u8,
        &[_]u8{
            0x28, 0xb5, 0x2f, 0xfd, // magic
            0x24, // descriptor: single-segment, checksum
            0x00, // Frame_Content_Size: 0
            0x01, 0x00, 0x00, // raw, last, size 0
            0x99, 0xe9, 0xd8, 0x51, // XXH64("") low 4 bytes, little-endian
        },
        target[0..written],
    );
}

test "maxCompressedLength bounds every emission" {
    // The bound is the raw worst case: the header cap (the 18 bytes a
    // dictionary frame's header can take), 3 bytes per 128-KiB block, the
    // source, and the trailer. Incompressible data reaches it; compressible
    // data stays under it.
    try testing.expectEqual(@as(usize, 25), maxCompressedLength(0));
    try testing.expectEqual(@as(usize, 26), maxCompressedLength(1));
    var source: [300 * 1024]u8 = undefined;
    golden.fillShape(.random, &source);
    const bound = maxCompressedLength(source.len);
    const frame_buffer = try testing.allocator.alloc(u8, bound);
    defer testing.allocator.free(frame_buffer);
    const written = try compress(&source, frame_buffer, .{});
    try testing.expect(written <= bound);
    // Three raw blocks (128 KiB, 128 KiB, 44 KiB), a 9-byte header (magic,
    // descriptor, the 4-byte Frame_Content_Size form), the trailer.
    try testing.expectEqual(@as(usize, 300 * 1024 + 3 * 3 + 9 + 4), written);
    // One byte under the raw form's need fails before the last write.
    try testing.expectError(
        error.BufferTooSmall,
        compress(&source, frame_buffer[0 .. written - 1], .{}),
    );
}

test "level 3 round-trips through the landed decoder" {
    // RFC 8878 §3.1.1 — the dfast class's frames decode to the source, byte
    // for byte, over every shape and across the parameter ladder's classes:
    // the mls-4 tiny classes, the 128-KB and 256-KB classes, and the
    // windowed path above 512 KB.
    var source: [600 * 1024]u8 = undefined;
    const sizes = [_]usize{
        0,      1,      6,      7,      8,      31,     32,     100,
        255,    256,    1024,   4096,   16384,  32768,  65536,  131071,
        131072, 131073, 200000, 262144, 300000, 524288, 524289, 600 * 1024,
    };
    for ([_]golden.Shape{ .text, .rle, .random, .skewlit }) |shape| {
        for (sizes) |size| {
            golden.fillShape(shape, source[0..size]);
            const frame_buffer = try testing.allocator.alloc(
                u8,
                maxCompressedLength(size),
            );
            defer testing.allocator.free(frame_buffer);
            const written = try compress(source[0..size], frame_buffer, .{
                .level = .@"3",
            });
            const plain = try testing.allocator.alloc(u8, size);
            defer testing.allocator.free(plain);
            internal.sentinel.fill(plain);
            const decoded = try decode.decompress(frame_buffer[0..written], plain, null);
            try testing.expectEqual(size, decoded);
            try testing.expectEqualSlices(u8, source[0..size], plain[0..decoded]);
            try internal.sentinel.expect(plain, decoded);
        }
    }
    for ([_]golden.Shape{ .html, .mixed, .words, .zeros }) |shape| {
        for ([_]usize{ 100, 4096, 65536, 131072, 300000 }) |size| {
            golden.fillShape(shape, source[0..size]);
            const frame_buffer = try testing.allocator.alloc(
                u8,
                maxCompressedLength(size),
            );
            defer testing.allocator.free(frame_buffer);
            const written = try compress(source[0..size], frame_buffer, .{
                .level = .@"3",
            });
            const plain = try testing.allocator.alloc(u8, size);
            defer testing.allocator.free(plain);
            internal.sentinel.fill(plain);
            const decoded = try decode.decompress(frame_buffer[0..written], plain, null);
            try testing.expectEqual(size, decoded);
            try testing.expectEqualSlices(u8, source[0..size], plain[0..decoded]);
            try internal.sentinel.expect(plain, decoded);
        }
    }
}

test "our level-3 frame is the CLI's own bytes" {
    // RFC 8878 §3.1 — the whole emission, header through trailer, for every
    // fixture class: our level-3 (dfast) frame reproduces the pinned CLI
    // v1.5.7's `zstd -3` bytes exactly, and each CLI frame decodes back
    // through our decoder to the input. The fixture bytes and their verdicts
    // are `golden.zig`'s `encode3_*` group. The set straddles every
    // `clevels.h` size class: the mls-4 tiny and 128-256-KB rows, the
    // mls-5 16-128-KB and default rows.
    var source: [600 * 1024]u8 = undefined;
    const cases = [_]struct {
        name: []const u8,
        shape: golden.Shape,
        size: usize,
        expected: []const u8,
    }{
        .{ .name = "text-100", .shape = .text, .size = 100, .expected = &golden.encode3_text_100 },
        .{
            .name = "text-1024",
            .shape = .text,
            .size = 1024,
            .expected = &golden.encode3_text_1024,
        },
        .{
            .name = "text-32768",
            .shape = .text,
            .size = 32768,
            .expected = &golden.encode3_text_32768,
        },
        .{
            .name = "html-32768",
            .shape = .html,
            .size = 32768,
            .expected = &golden.encode3_html_32768,
        },
        .{
            .name = "rle-32768",
            .shape = .rle,
            .size = 32768,
            .expected = &golden.encode3_rle_32768,
        },
        .{
            .name = "words-4096",
            .shape = .words,
            .size = 4096,
            .expected = &golden.encode3_words_4096,
        },
        .{
            .name = "skewlit-4096",
            .shape = .skewlit,
            .size = 4096,
            .expected = &golden.encode3_skewlit_4096,
        },
        .{
            .name = "rle-133005",
            .shape = .rle,
            .size = 133005,
            .expected = &golden.encode3_rle_133005,
        },
        .{
            .name = "text-600000",
            .shape = .text,
            .size = 600000,
            .expected = &golden.encode3_text_600000,
        },
    };
    for (cases) |case| {
        const input = source[0..case.size];
        golden.fillShape(case.shape, input);
        const target = try testing.allocator.alloc(u8, maxCompressedLength(input.len));
        defer testing.allocator.free(target);
        const written = try compress(input, target, .{ .level = .@"3" });
        try testing.expectEqual(case.expected.len, written);
        try testing.expectEqualSlices(u8, case.expected, target[0..written]);
        // The CLI's frame decodes through our decoder to the input.
        const plain = try testing.allocator.alloc(u8, input.len);
        defer testing.allocator.free(plain);
        internal.sentinel.fill(plain);
        const decoded = try decode.decompress(case.expected, plain, null);
        try testing.expectEqual(input.len, decoded);
        try testing.expectEqualSlices(u8, input, plain[0..decoded]);
        try internal.sentinel.expect(plain, decoded);
    }
}

test "the level-3 pre-splitter cuts a full block at a chunk boundary" {
    // The dfast class's pre-block splitter (`split_compress`, the C's
    // `ZSTD_optimalBlockSize` over `ZSTD_splitBlock_byChunks`): once a frame
    // has saved at least 3 bytes, a full 128-KiB block whose byte fingerprints
    // change partway through is cut at an 8-KiB chunk boundary, so the frame
    // carries more blocks than the block size alone implies. This input is a
    // compressible first block (so the savings gate opens), then one full
    // block of an RLE run followed by random bytes: the regime change at
    // 64 KiB is the split point. The CLI's own `zstd -3` frame splits there
    // too (the `just zstd-oracle` lane pins the bytes).
    var source: [3 * block_compress.max_block_size]u8 = undefined;
    const total = 131072 + 65536 + 65536 + 1000;
    golden.fillShape(.text, source[0..131072]);
    fastmem.set(u8, source[131072..][0..65536], 0x41);
    golden.fillShape(.random, source[196608..][0..65536]);
    fastmem.copy(u8, source[262144..][0..1000], source[0..1000]);
    const target = try testing.allocator.alloc(u8, maxCompressedLength(total));
    defer testing.allocator.free(target);
    const written = try compress(source[0..total], target, .{ .level = .@"3" });
    var cursor = headerLenFor(target, written);
    var blocks: usize = 0;
    var split_seen = false;
    while (true) {
        const header = try block.parseHeader(target[cursor..]);
        blocks += 1;
        if (header.block_size == 65536) split_seen = true;
        cursor += block.block_header_len + block.contentLength(header);
        if (header.last_block) break;
    }
    try testing.expectEqual(written - frame.checksum_len, cursor);
    // The 128-KiB block was cut at the 64-KiB regime change: the frame has
    // more blocks than the block size alone would produce (three full blocks
    // and the tail here), and one of them is the 64-KiB piece.
    try testing.expect(split_seen);
    try testing.expect(blocks > total / block_compress.max_block_size);
    // The frame still decodes to the source.
    const plain = try testing.allocator.alloc(u8, total);
    defer testing.allocator.free(plain);
    internal.sentinel.fill(plain);
    const decoded = try decode.decompress(target[0..written], plain, null);
    try testing.expectEqual(total, decoded);
    try testing.expectEqualSlices(u8, source[0..total], plain[0..decoded]);
    try internal.sentinel.expect(plain, decoded);
}

test "compress round-trips at level 3 with a dictionary, both match-region shapes" {
    // RFC 8878 §5 — the dictionary is virtual past at level 3 too: the attach
    // path (a source at or below the 16-KiB dfast cutoff) and the copy path
    // (a larger source, its tables copied into the frame's own).
    const trained = try parseDictionary(golden.dict_trained);
    defer testing.allocator.destroy(trained);
    const raw = try initRawDictionary(golden.dict_trained[115..]);
    defer testing.allocator.destroy(raw);
    var source: [600 * 1024]u8 = undefined;
    const sizes = [_]usize{
        0,      1,      6,          7,    8,     31,    100,   255,
        256,    1024,   4096,       8192, 16384, 16385, 65536, 131072,
        300000, 524289, 600 * 1024,
    };
    for ([_]golden.Shape{ .text, .rle, .random, .skewlit }) |shape| {
        for (sizes) |size| {
            golden.fillShape(shape, source[0..size]);
            const frame_buffer = try testing.allocator.alloc(
                u8,
                maxCompressedLength(size),
            );
            defer testing.allocator.free(frame_buffer);
            const written = try compress(source[0..size], frame_buffer, .{
                .level = .@"3",
                .dict = trained,
            });
            const plain = try testing.allocator.alloc(u8, size);
            defer testing.allocator.free(plain);
            internal.sentinel.fill(plain);
            const decoded = try decode.decompress(frame_buffer[0..written], plain, trained);
            try testing.expectEqual(size, decoded);
            try testing.expectEqualSlices(u8, source[0..size], plain[0..decoded]);
            try internal.sentinel.expect(plain, decoded);
        }
    }
    // A raw dictionary: content only, no entropy tables, the default
    // repcodes, no ID.
    for ([_]usize{ 0, 100, 16385, 300000 }) |size| {
        golden.fillShape(.text, source[0..size]);
        const frame_buffer = try testing.allocator.alloc(u8, maxCompressedLength(size));
        defer testing.allocator.free(frame_buffer);
        const written = try compress(source[0..size], frame_buffer, .{
            .level = .@"3",
            .dict = raw,
        });
        const header = try frame.parseHeader(frame_buffer[frame.magic_len..written]);
        try testing.expectEqual(@as(?u32, null), header.dictionary_id);
        const plain = try testing.allocator.alloc(u8, size);
        defer testing.allocator.free(plain);
        internal.sentinel.fill(plain);
        const decoded = try decode.decompress(frame_buffer[0..written], plain, raw);
        try testing.expectEqual(size, decoded);
        try testing.expectEqualSlices(u8, source[0..size], plain[0..decoded]);
        try internal.sentinel.expect(plain, decoded);
    }
}

test "the level-3 with-dictionary frames are the CLI's own bytes" {
    // RFC 8878 §3.1 + §5 — the whole emission with a dictionary at level 3:
    // our frame reproduces the pinned CLI v1.5.7's
    // `zstd -D dict-trained.bin -3` bytes exactly on every corpus shape, and
    // each CLI frame decodes back through our decoder with the dictionary.
    // The fixtures and their CLI verdicts are `golden.zig`'s `dict3_encode_*`
    // group; the 16-KiB pair brackets dfast's attach/copy switch.
    const trained = try parseDictionary(golden.dict_trained);
    defer testing.allocator.destroy(trained);
    var source: [600 * 1024]u8 = undefined;
    const cases = [_]struct {
        name: []const u8,
        shape: golden.Shape,
        size: usize,
        expected: []const u8,
    }{
        .{
            .name = "text-100",
            .shape = .text,
            .size = 100,
            .expected = &golden.dict3_encode_text_100,
        },
        .{
            .name = "text-8192",
            .shape = .text,
            .size = 8192,
            .expected = &golden.dict3_encode_text_8192,
        },
        .{
            .name = "text-16385",
            .shape = .text,
            .size = 16385,
            .expected = &golden.dict3_encode_text_16385,
        },
        .{
            .name = "html-65536",
            .shape = .html,
            .size = 65536,
            .expected = &golden.dict3_encode_html_65536,
        },
        .{
            .name = "rle-133005",
            .shape = .rle,
            .size = 133005,
            .expected = &golden.dict3_encode_rle_133005,
        },
        .{
            .name = "words-4096",
            .shape = .words,
            .size = 4096,
            .expected = &golden.dict3_encode_words_4096,
        },
    };
    for (cases) |case| {
        const input = source[0..case.size];
        golden.fillShape(case.shape, input);
        const target = try testing.allocator.alloc(u8, maxCompressedLength(input.len));
        defer testing.allocator.free(target);
        const written = try compress(input, target, .{ .level = .@"3", .dict = trained });
        try testing.expectEqual(case.expected.len, written);
        try testing.expectEqualSlices(u8, case.expected, target[0..written]);
        const plain = try testing.allocator.alloc(u8, input.len);
        defer testing.allocator.free(plain);
        internal.sentinel.fill(plain);
        const decoded = try decode.decompress(case.expected, plain, trained);
        try testing.expectEqual(input.len, decoded);
        try testing.expectEqualSlices(u8, input, plain[0..decoded]);
        try internal.sentinel.expect(plain, decoded);
    }
}

test "level 2 round-trips through the landed decoder" {
    // RFC 8878 §3.1.1 — the level-2 class's frames (fast in the default,
    // <= 128-KiB, and <= 16-KiB classes; dfast in the <= 256-KiB class)
    // decode to the source, byte for byte, with the sentinel check.
    var source: [600 * 1024]u8 = undefined;
    const sizes = [_]usize{
        0,      1,      6,      7,      8,      31,     32,     100,
        255,    256,    1024,   4096,   16384,  16385,  32768,  65536,
        131072, 131073, 200000, 262144, 262145, 300000, 524288, 600 * 1024,
    };
    for ([_]golden.Shape{ .text, .rle, .random, .skewlit }) |shape| {
        for (sizes) |size| {
            golden.fillShape(shape, source[0..size]);
            const frame_buffer = try testing.allocator.alloc(
                u8,
                maxCompressedLength(size),
            );
            defer testing.allocator.free(frame_buffer);
            const written = try compress(source[0..size], frame_buffer, .{
                .level = .@"2",
            });
            const plain = try testing.allocator.alloc(u8, size);
            defer testing.allocator.free(plain);
            internal.sentinel.fill(plain);
            const decoded = try decode.decompress(frame_buffer[0..written], plain, null);
            try testing.expectEqual(size, decoded);
            try testing.expectEqualSlices(u8, source[0..size], plain[0..decoded]);
            try internal.sentinel.expect(plain, decoded);
        }
    }
    for ([_]golden.Shape{ .html, .mixed, .words, .zeros }) |shape| {
        for ([_]usize{ 100, 4096, 65536, 131072, 300000 }) |size| {
            golden.fillShape(shape, source[0..size]);
            const frame_buffer = try testing.allocator.alloc(
                u8,
                maxCompressedLength(size),
            );
            defer testing.allocator.free(frame_buffer);
            const written = try compress(source[0..size], frame_buffer, .{
                .level = .@"2",
            });
            const plain = try testing.allocator.alloc(u8, size);
            defer testing.allocator.free(plain);
            internal.sentinel.fill(plain);
            const decoded = try decode.decompress(frame_buffer[0..written], plain, null);
            try testing.expectEqual(size, decoded);
            try testing.expectEqualSlices(u8, source[0..size], plain[0..decoded]);
            try internal.sentinel.expect(plain, decoded);
        }
    }
}

test "our level-2 frame is the CLI's own bytes" {
    // RFC 8878 §3.1 — the whole emission at level 2 for one anchor per size
    // class and finder strategy: the CLI v1.5.7's `zstd -2` file-form frame
    // byte for byte (`golden.zig`'s `encode2_*` group). Each CLI frame
    // decodes back through our decoder to the input.
    var source: [300 * 1024]u8 = undefined;
    const cases = [_]struct {
        name: []const u8,
        shape: golden.Shape,
        size: usize,
        expected: []const u8,
    }{
        .{ .name = "text-100", .shape = .text, .size = 100, .expected = &golden.encode2_text_100 },
        .{
            .name = "text-32768",
            .shape = .text,
            .size = 32768,
            .expected = &golden.encode2_text_32768,
        },
        .{
            .name = "html-65536",
            .shape = .html,
            .size = 65536,
            .expected = &golden.encode2_html_65536,
        },
        .{
            .name = "words-4096",
            .shape = .words,
            .size = 4096,
            .expected = &golden.encode2_words_4096,
        },
        .{
            .name = "rle-133005",
            .shape = .rle,
            .size = 133005,
            .expected = &golden.encode2_rle_133005,
        },
        .{
            .name = "text-265000",
            .shape = .text,
            .size = 265000,
            .expected = &golden.encode2_text_265000,
        },
    };
    for (cases) |case| {
        const input = source[0..case.size];
        golden.fillShape(case.shape, input);
        const target = try testing.allocator.alloc(u8, maxCompressedLength(input.len));
        defer testing.allocator.free(target);
        const written = try compress(input, target, .{ .level = .@"2" });
        try testing.expectEqual(case.expected.len, written);
        try testing.expectEqualSlices(u8, case.expected, target[0..written]);
        const plain = try testing.allocator.alloc(u8, input.len);
        defer testing.allocator.free(plain);
        internal.sentinel.fill(plain);
        const decoded = try decode.decompress(case.expected, plain, null);
        try testing.expectEqual(input.len, decoded);
        try testing.expectEqualSlices(u8, input, plain[0..decoded]);
        try internal.sentinel.expect(plain, decoded);
    }
}

test "compress round-trips at level 2 with a dictionary, both match-region shapes" {
    // RFC 8878 §5 — the level-2 dictionary path: any source at or below the
    // fast class's 8-KiB attach cutoff attaches the CDict, and a larger one
    // copies its table into the frame. The trained dictionary's file length
    // lands in the <= 16-KiB class, so the CDict's strategy is fast even
    // when the source itself sits in the dfast size class (133005 bytes).
    const trained = try parseDictionary(golden.dict_trained);
    defer testing.allocator.destroy(trained);
    const raw = try initRawDictionary(golden.dict_trained[115..]);
    defer testing.allocator.destroy(raw);
    var source: [300 * 1024]u8 = undefined;
    const sizes = [_]usize{
        0,     1,     31,    100,    1024,   4096,   8192, 8193,
        16384, 16385, 65536, 133005, 200000, 264000,
    };
    for ([_]golden.Shape{ .text, .rle, .random, .skewlit }) |shape| {
        for (sizes) |size| {
            golden.fillShape(shape, source[0..size]);
            const frame_buffer = try testing.allocator.alloc(
                u8,
                maxCompressedLength(size),
            );
            defer testing.allocator.free(frame_buffer);
            const written = try compress(source[0..size], frame_buffer, .{
                .level = .@"2",
                .dict = trained,
            });
            const plain = try testing.allocator.alloc(u8, size);
            defer testing.allocator.free(plain);
            internal.sentinel.fill(plain);
            const decoded = try decode.decompress(frame_buffer[0..written], plain, trained);
            try testing.expectEqual(size, decoded);
            try testing.expectEqualSlices(u8, source[0..size], plain[0..decoded]);
            try internal.sentinel.expect(plain, decoded);
        }
    }
    // A raw dictionary: content only, no entropy tables, the default
    // repcodes, no ID.
    for ([_]usize{ 0, 100, 8192, 8193, 200000 }) |size| {
        golden.fillShape(.text, source[0..size]);
        const frame_buffer = try testing.allocator.alloc(u8, maxCompressedLength(size));
        defer testing.allocator.free(frame_buffer);
        const written = try compress(source[0..size], frame_buffer, .{
            .level = .@"2",
            .dict = raw,
        });
        const plain = try testing.allocator.alloc(u8, size);
        defer testing.allocator.free(plain);
        internal.sentinel.fill(plain);
        const decoded = try decode.decompress(frame_buffer[0..written], plain, raw);
        try testing.expectEqual(size, decoded);
        try testing.expectEqualSlices(u8, source[0..size], plain[0..decoded]);
        try internal.sentinel.expect(plain, decoded);
    }
}

test "the level-2 with-dictionary frames are the CLI's own bytes" {
    // RFC 8878 §3.1 + §5 — our level-2 frames over `dict_trained` reproduce
    // the CLI v1.5.7's `zstd -D dict-trained.bin -2` bytes exactly: the
    // 8-KiB attach/copy switch at 100 and 8193 bytes, and the 133005-byte
    // source whose dfast size class still runs the CDict's fast strategy.
    const trained = try parseDictionary(golden.dict_trained);
    defer testing.allocator.destroy(trained);
    var source: [300 * 1024]u8 = undefined;
    const cases = [_]struct {
        shape: golden.Shape,
        size: usize,
        expected: []const u8,
    }{
        .{ .shape = .text, .size = 100, .expected = &golden.dict2_encode_text_100 },
        .{ .shape = .text, .size = 8193, .expected = &golden.dict2_encode_text_8193 },
        .{
            .shape = .text,
            .size = 133005,
            .expected = &golden.dict2_encode_text_133005,
        },
    };
    for (cases) |case| {
        const input = source[0..case.size];
        golden.fillShape(case.shape, input);
        const target = try testing.allocator.alloc(u8, maxCompressedLength(input.len));
        defer testing.allocator.free(target);
        const written = try compress(input, target, .{ .level = .@"2", .dict = trained });
        try testing.expectEqual(case.expected.len, written);
        try testing.expectEqualSlices(u8, case.expected, target[0..written]);
        const plain = try testing.allocator.alloc(u8, input.len);
        defer testing.allocator.free(plain);
        internal.sentinel.fill(plain);
        const decoded = try decode.decompress(case.expected, plain, trained);
        try testing.expectEqual(input.len, decoded);
        try testing.expectEqualSlices(u8, input, plain[0..decoded]);
        try internal.sentinel.expect(plain, decoded);
    }
}

test "compressBuffered and compressAlloc write the same frames, and the buffers are level-sized" {
    // The three one-shot forms are the same encoder: the stack form, the
    // caller-owned Buffer(max_level), and the allocator pump produce the same
    // bytes for every level the buffer capacity serves. The buffers are
    // sized for the worst tables among levels <= max_level.
    const gpa = testing.allocator;
    var source: [270 * 1024]u8 = undefined;
    golden.fillShape(.text, &source);
    const input = source[0..270_000];
    const expected = try gpa.alloc(u8, maxCompressedLength(input.len));
    defer gpa.free(expected);
    inline for (.{ .@"1", .@"2", .@"3" }) |level| {
        const expected_len = try compress(input, expected, .{ .level = level });
        const buffer = try gpa.create(Buffer(level));
        defer gpa.destroy(buffer);
        const buffered = try gpa.alloc(u8, expected.len);
        defer gpa.free(buffered);
        const buffered_len = try compressBuffered(
            level,
            input,
            buffered,
            buffer,
            .{ .level = level },
        );
        try testing.expectEqual(expected_len, buffered_len);
        try testing.expectEqualSlices(u8, expected[0..expected_len], buffered[0..buffered_len]);
        const allocated = try gpa.alloc(u8, expected.len);
        defer gpa.free(allocated);
        const allocated_len = try compressAlloc(gpa, input, allocated, .{ .level = level });
        try testing.expectEqual(expected_len, allocated_len);
        try testing.expectEqualSlices(
            u8,
            expected[0..expected_len],
            allocated[0..allocated_len],
        );
    }
    try testing.expectEqual(@as(usize, 786_436), @sizeOf(Buffer(.@"1")));
    try testing.expectEqual(@as(usize, 983_044), @sizeOf(Buffer(.@"2")));
    try testing.expectEqual(@as(usize, 1_441_796), @sizeOf(Buffer(.@"3")));
    try testing.expectEqual(@as(usize, 2_883_588), @sizeOf(Buffer(.@"4")));
    try testing.expectEqual(@as(usize, 4_325_380), @sizeOf(Buffer(.@"5")));
    try testing.expectEqual(@as(usize, 4_325_380), @sizeOf(Buffer(.@"6")));
    try testing.expectEqual(@as(usize, 6_946_820), @sizeOf(Buffer(.@"7")));
    try testing.expectEqual(@as(usize, 6_946_820), @sizeOf(Buffer(.@"8")));
    try testing.expectEqual(@as(usize, 12_189_700), @sizeOf(Buffer(.@"9")));
    try testing.expectEqual(@as(usize, 22_675_460), @sizeOf(Buffer(.@"10")));
    try testing.expectEqual(@as(usize, 22_890_116), @sizeOf(Buffer(.@"11")));
    try testing.expectEqual(@as(usize, 44_910_212), @sizeOf(Buffer(.@"12")));
    try testing.expectEqual(@as(usize, 51_201_668), @sizeOf(Buffer(.@"13")));
    try testing.expectEqual(@as(usize, 51_660_420), @sizeOf(Buffer(.@"14")));
    try testing.expectEqual(@as(usize, 68_437_636), @sizeOf(Buffer(.@"15")));
    try testing.expectEqual(@as(usize, 68_437_636), @sizeOf(Buffer(.@"16")));
    try testing.expectEqual(@as(usize, 68_437_636), @sizeOf(Buffer(.@"17")));
    try testing.expectEqual(@as(usize, 68_437_636), @sizeOf(Buffer(.@"18")));
    try testing.expectEqual(@as(usize, 85_214_852), @sizeOf(Buffer(.@"19")));
    try testing.expectEqual(@as(usize, 786_436), @sizeOf(DefaultBuffer));
    // Levels 11-19 are representable; the unimplemented levels are not.
    // The named forward refusals exist in the public error set.
    try testing.expectEqual(@as(?Level, .@"11"), Level.fromInt(11));
    try testing.expectEqual(@as(?Level, .@"12"), Level.fromInt(12));
    try testing.expectEqual(@as(?Level, .@"13"), Level.fromInt(13));
    try testing.expectEqual(@as(?Level, .@"14"), Level.fromInt(14));
    try testing.expectEqual(@as(?Level, .@"15"), Level.fromInt(15));
    try testing.expectEqual(@as(?Level, .@"16"), Level.fromInt(16));
    try testing.expectEqual(@as(?Level, .@"17"), Level.fromInt(17));
    try testing.expectEqual(@as(?Level, .@"18"), Level.fromInt(18));
    try testing.expectEqual(@as(?Level, .@"19"), Level.fromInt(19));
    try testing.expectEqual(@as(?Level, null), Level.fromInt(20));
    const refusal: Error = error.BufferRequired;
    try testing.expectEqual(error.BufferRequired, refusal);
    try testing.expectEqual(error.DictionaryUnsupported, @as(Error, error.DictionaryUnsupported));
    try testing.expectEqual(error.OutOfMemory, @as(AllocError, error.OutOfMemory));
}

test "compress is deterministic" {
    var source: [64 * 1024]u8 = undefined;
    golden.fillShape(.mixed, &source);
    const first = try testing.allocator.alloc(u8, maxCompressedLength(source.len));
    defer testing.allocator.free(first);
    const second = try testing.allocator.alloc(u8, maxCompressedLength(source.len));
    defer testing.allocator.free(second);
    const first_len = try compress(&source, first, .{});
    const second_len = try compress(&source, second, .{});
    try testing.expectEqual(first_len, second_len);
    try testing.expectEqualSlices(u8, first[0..first_len], second[0..second_len]);
}

test "our level-1 frame is the CLI's own bytes" {
    // RFC 8878 §3.1 — the whole emission, header through trailer, for every
    // fixture class: our level-1 frame reproduces the pinned CLI v1.5.7's
    // `zstd -1` bytes exactly, and each CLI frame decodes back through our
    // decoder to the input. The fixture bytes and their verdicts are
    // `golden.zig`'s `encode_*` group.
    var source: [600 * 1024]u8 = undefined;
    const cases = [_]struct {
        name: []const u8,
        shape: golden.Shape,
        size: usize,
        expected: []const u8,
    }{
        .{ .name = "text-100", .shape = .text, .size = 100, .expected = &golden.encode_text_100 },
        .{
            .name = "text-1024",
            .shape = .text,
            .size = 1024,
            .expected = &golden.encode_text_1024,
        },
        .{
            .name = "text-32768",
            .shape = .text,
            .size = 32768,
            .expected = &golden.encode_text_32768,
        },
        .{
            .name = "text-65536",
            .shape = .text,
            .size = 65536,
            .expected = &golden.encode_text_65536,
        },
        .{
            .name = "html-32768",
            .shape = .html,
            .size = 32768,
            .expected = &golden.encode_html_32768,
        },
        .{
            .name = "html-65536",
            .shape = .html,
            .size = 65536,
            .expected = &golden.encode_html_65536,
        },
        .{
            .name = "rle-32768",
            .shape = .rle,
            .size = 32768,
            .expected = &golden.encode_rle_32768,
        },
        .{
            .name = "rle-65536",
            .shape = .rle,
            .size = 65536,
            .expected = &golden.encode_rle_65536,
        },
        .{
            .name = "words-495",
            .shape = .words,
            .size = 495,
            .expected = &golden.encode_words_495,
        },
        .{
            .name = "words-4096",
            .shape = .words,
            .size = 4096,
            .expected = &golden.encode_words_4096,
        },
        .{
            .name = "skewlit-4096",
            .shape = .skewlit,
            .size = 4096,
            .expected = &golden.encode_skewlit_4096,
        },
        .{
            .name = "text-600000",
            .shape = .text,
            .size = 600000,
            .expected = &golden.encode_text_600000,
        },
    };
    for (cases) |case| {
        const input = source[0..case.size];
        golden.fillShape(case.shape, input);
        const target = try testing.allocator.alloc(u8, maxCompressedLength(input.len));
        defer testing.allocator.free(target);
        const written = try compress(input, target, .{});
        try testing.expectEqual(case.expected.len, written);
        try testing.expectEqualSlices(u8, case.expected, target[0..written]);
        // The CLI's frame decodes through our decoder to the input.
        const plain = try testing.allocator.alloc(u8, input.len);
        defer testing.allocator.free(plain);
        internal.sentinel.fill(plain);
        const decoded = try decode.decompress(case.expected, plain, null);
        try testing.expectEqual(input.len, decoded);
        try testing.expectEqualSlices(u8, input, plain[0..decoded]);
        try internal.sentinel.expect(plain, decoded);
    }
}

test "the witness inputs reproduce the CLI's frames, guarding three fixes' reverts" {
    // RFC 8878 §3.1 — the M5 verification witnesses: real inputs whose
    // emitted frames the reviewer verified byte-identical to the CLI's.
    // The clamp-order pair guards the hash-clamp order in `forSource`
    // (zstd_compress.c:1552-1569: clamp the hash to the shrunk window
    // before flooring the window); the tree-tie pair guards the
    // integer-division tie rule in `writeTree` (`huf_compress.c`:
    // `hSize < maxSymbolValue/2` with integer division, not the float
    // shape). With either fix reverted, the frame differs from the
    // CLI's recorded bytes.
    const cases = [_]struct {
        name: []const u8,
        source: []const u8,
        expected: []const u8,
    }{
        .{
            .name = "clamp-order-85B",
            .source = &golden.clamp_order_85b_source,
            .expected = &golden.clamp_order_85b_frame,
        },
        .{
            .name = "clamp-order-94B",
            .source = &golden.clamp_order_94b_source,
            .expected = &golden.clamp_order_94b_frame,
        },
        .{
            .name = "tree-tie-584B",
            .source = &golden.tree_tie_584b_source,
            .expected = &golden.tree_tie_584b_frame,
        },
        .{
            .name = "tree-tie-890B",
            .source = &golden.tree_tie_890b_source,
            .expected = &golden.tree_tie_890b_frame,
        },
    };
    var target: [700 * 1024]u8 = undefined;
    for (cases) |case| {
        const written = try compress(case.source, &target, .{});
        try testing.expectEqualSlices(u8, case.expected, target[0..written]);
        // and the frame decodes back through our decoder.
        var plain: [700 * 1024]u8 = undefined;
        const n = try decode.decompress(case.expected, &plain, null);
        try testing.expectEqual(case.source.len, n);
    }
}

test "the emission ladder picks the CLI's block forms" {
    // RFC 8878 §3.1.1.2 — the corpus shapes' block forms: incompressible
    // noise is stored Raw at exactly Block_Size; a one-byte run is a single
    // RLE block after the frame's first; a repeated phrase is one Compressed
    // block. The block headers are read straight off the frames.
    var source: [64 * 1024]u8 = undefined;
    // The rle shape: one RLE block (the first block is never RLE, but the
    // whole 32-KiB block compresses to 4 bytes, so it is Compressed first).
    golden.fillShape(.rle, source[0..32768]);
    const rle_frame = try testing.allocator.alloc(u8, maxCompressedLength(source.len));
    defer testing.allocator.free(rle_frame);
    const rle_len = try compress(source[0..32768], rle_frame, .{});
    const rle_header = try block.parseHeader(rle_frame[headerLenFor(rle_frame, rle_len)..]);
    try testing.expectEqual(block.BlockType.compressed, rle_header.block_type);
    // The random shape: one Raw block at exactly the block size.
    golden.fillShape(.random, source[0..32768]);
    const random_frame = try testing.allocator.alloc(u8, maxCompressedLength(source.len));
    defer testing.allocator.free(random_frame);
    const random_len = try compress(source[0..32768], random_frame, .{});
    const random_offset = headerLenFor(random_frame, random_len);
    const random_header = try block.parseHeader(random_frame[random_offset..]);
    try testing.expectEqual(block.BlockType.raw, random_header.block_type);
    try testing.expectEqual(@as(usize, 32768), random_header.block_size);
    try testing.expect(random_header.last_block);
    // The 600 KB text frame: windowed, five blocks, the last one last.
    var big: [600 * 1024]u8 = undefined;
    golden.fillShape(.text, &big);
    const big_frame = try testing.allocator.alloc(u8, maxCompressedLength(big.len));
    defer testing.allocator.free(big_frame);
    const big_len = try compress(&big, big_frame, .{});
    var cursor = headerLenFor(big_frame, big_len);
    var blocks: usize = 0;
    while (true) {
        const header = try block.parseHeader(big_frame[cursor..]);
        blocks += 1;
        cursor += block.block_header_len + block.contentLength(header);
        if (header.last_block) break;
    }
    try testing.expectEqual(@as(usize, 5), blocks);
    // The chain ends at the trailer.
    try testing.expectEqual(big_len - frame.checksum_len, cursor);
}

/// The scan-exit input's length: one block of the ladder's 128-KiB class.
const scan_exit_len = 2048;
/// The input's prefix: the corpus phrase, whose scan runs at step 2.
const scan_exit_text_len = 384;
/// Where the 8-byte repeat is planted: inside the block's last 16 bytes,
/// where only a scan restarted with its step reset to 2 would reach it.
const scan_exit_plant = 2033;

/// Fill the scan-exit input: `scan_exit_text_len` bytes of the corpus phrase,
/// then PRNG noise (which grows the scan's step), then the planted repeat.
fn fillScanExitInput(source: []u8) void {
    assert(source.len == scan_exit_len);
    const phrase = "the quick brown fox jumps over the lazy dog. ";
    for (source[0..scan_exit_text_len], 0..) |*byte, index| {
        byte.* = phrase[index % phrase.len];
    }
    var rng: DefaultPrng = .init(0xB3B);
    for (source[scan_exit_text_len..]) |*byte| byte.* = rng.random().int(u8);
    fastmem.copy(u8, source[scan_exit_plant..][0..8], source[0..8]);
}

test "the scan stops at the block's end, never restarting at it" {
    // The C's scan loop exits at `ip3 >= ilimit` into `_cleanup`
    // (`zstd_fast.c:348-350`), which ends the block; only a match's
    // `goto _start` re-enters with the step reset. A restart on the natural
    // exit rescans the tail at step 2 and finds matches the C never visits:
    // this input plants one in the block's last 16 bytes, and the CLI's own
    // frame (the `encode_scan_exit` fixture) does not carry it.
    var source: [scan_exit_len]u8 = undefined;
    fillScanExitInput(&source);
    const target = try testing.allocator.alloc(u8, maxCompressedLength(source.len));
    defer testing.allocator.free(target);
    const written = try compress(&source, target, .{});
    try testing.expectEqual(golden.encode_scan_exit.len, written);
    try testing.expectEqualSlices(u8, &golden.encode_scan_exit, target[0..written]);
}

test "the one-shot encodes a source over 4 GiB" {
    // The finder's table holds `u32` positions, so the one-shot slides the
    // table's base with the block start (`rebaseTable`, the Writer's
    // `compact` condition): a source over 4 GiB must not overflow a position
    // (`match_compress`'s `@intCast`s) nor emit an offset past the declared
    // Window_Size. 4 GiB of zeros is one match-rich first block and RLE
    // blocks after it, so the frame is about 131 KiB and the target can stay
    // small. The frame's header, block chain, and checksum are checked
    // structurally; a full decode would need a second 4 GiB buffer.
    // A 32-bit `usize` cannot hold the source at all (and its slices cannot
    // reach past 4 GiB), so the test exists only on 64-bit targets. It needs
    // about 4 GiB of memory plus the 1-MiB target.
    if (@bitSizeOf(usize) >= 64) {
        const total: usize = (1 << 32) + 256 * 1024;
        const source = try std.heap.page_allocator.alloc(u8, total);
        defer std.heap.page_allocator.free(source);
        fastmem.set(u8, source, 0);
        const target = try testing.allocator.alloc(u8, 1 << 20);
        defer testing.allocator.free(target);
        const written = try compress(source, target, .{});
        try testing.expect(written < target.len);
        const header = try frame.parseHeader(target[frame.magic_len..written]);
        try testing.expectEqual(@as(?u64, total), header.content_size);
        // The block chain: 128-KiB blocks of one repeated byte are RLE blocks
        // after the first, and the chain ends at the trailer with Last_Block
        // set on its last block (`§3.1.1.2`).
        var cursor = headerLenFor(target, written);
        var blocks: usize = 0;
        while (true) {
            const block_header = try block.parseHeader(target[cursor..written]);
            cursor += block.block_header_len + block.contentLength(block_header);
            blocks += 1;
            if (block_header.last_block) break;
        }
        try testing.expectEqual((total - 1) / block_compress.max_block_size + 1, blocks);
        try testing.expectEqual(written - frame.checksum_len, cursor);
    }
}

/// The frame header's length, from the parsed descriptor: the magic, the
/// descriptor, the optional Window_Descriptor, and the Frame_Content_Size
/// field (`§3.1.1.1`).
fn headerLenFor(frame_bytes: []const u8, frame_len: usize) usize {
    const header = frame.parseHeader(frame_bytes[frame.magic_len..frame_len]) catch unreachable;
    return frame.magic_len + header.bytes_consumed;
}

test "compress round-trips with a dictionary, both match-region shapes" {
    // RFC 8878 §5 — the dictionary is virtual past: every emitted offset
    // counts from the frame's start with the content behind it, and the
    // decoder's seeded tables decode the frame. Both of the C's match-region
    // shapes are exercised: the attach path (a source at or below the 8-KiB
    // cutoff, the dictionary a separate match state) and the copy path (a
    // larger source, its table copied into the frame's own).
    const trained = try parseDictionary(golden.dict_trained);
    defer testing.allocator.destroy(trained);
    const raw = try initRawDictionary(golden.dict_trained[115..]);
    defer testing.allocator.destroy(raw);
    var source: [600 * 1024]u8 = undefined;
    const sizes = [_]usize{
        0,      1,      6,          7,    8,    31,    100,   255,
        256,    1024,   4096,       8192, 8193, 16384, 65536, 131072,
        300000, 524289, 600 * 1024,
    };
    for ([_]golden.Shape{ .text, .rle, .random, .skewlit }) |shape| {
        for (sizes) |size| {
            golden.fillShape(shape, source[0..size]);
            _ = try expectDictRoundTrip(trained, source[0..size]);
        }
    }
    // The remaining shapes at the region boundaries.
    for ([_]golden.Shape{ .html, .mixed, .words, .zeros }) |shape| {
        for ([_]usize{ 100, 8192, 8193, 65536 }) |size| {
            golden.fillShape(shape, source[0..size]);
            _ = try expectDictRoundTrip(trained, source[0..size]);
        }
    }
    // A raw dictionary: content only, no entropy tables, the default
    // repcodes, no ID — the frame carries no Dictionary_ID field.
    for ([_]usize{ 0, 100, 8192, 8193, 300000 }) |size| {
        golden.fillShape(.text, source[0..size]);
        const frame_buffer = try testing.allocator.alloc(u8, maxCompressedLength(size));
        defer testing.allocator.free(frame_buffer);
        const written = try compress(source[0..size], frame_buffer, .{
            .level = .@"1",
            .dict = raw,
        });
        const header = try frame.parseHeader(frame_buffer[frame.magic_len..written]);
        // A raw dictionary names no ID, so the header carries no DID field.
        try testing.expectEqual(@as(?u32, null), header.dictionary_id);
        _ = try expectDictRoundTrip(raw, source[0..size]);
    }
}

test "the with-dictionary frames are the CLI's own bytes" {
    // RFC 8878 §3.1 + §5 — the whole emission, header through trailer, with a
    // dictionary: our level-1 frame reproduces the pinned CLI v1.5.7's
    // `zstd -D dict-trained.bin -1` bytes exactly on every corpus shape, and
    // each CLI frame decodes back through our decoder with the dictionary.
    // The fixtures and their CLI verdicts are `golden.zig`'s `dict_encode_*`
    // group; the 8-KiB pair brackets the C's attach/copy switch.
    const trained = try parseDictionary(golden.dict_trained);
    defer testing.allocator.destroy(trained);
    var source: [600 * 1024]u8 = undefined;
    const cases = [_]struct {
        name: []const u8,
        shape: golden.Shape,
        size: usize,
        expected: []const u8,
    }{
        .{
            .name = "text-100",
            .shape = .text,
            .size = 100,
            .expected = &golden.dict_encode_text_100,
        },
        .{
            .name = "text-8192",
            .shape = .text,
            .size = 8192,
            .expected = &golden.dict_encode_text_8192,
        },
        .{
            .name = "text-8193",
            .shape = .text,
            .size = 8193,
            .expected = &golden.dict_encode_text_8193,
        },
        .{
            .name = "text-65536",
            .shape = .text,
            .size = 65536,
            .expected = &golden.dict_encode_text_65536,
        },
        .{
            .name = "text-265000",
            .shape = .text,
            .size = 265000,
            .expected = &golden.dict_encode_text_265000,
        },
        .{
            .name = "html-65536",
            .shape = .html,
            .size = 65536,
            .expected = &golden.dict_encode_html_65536,
        },
        .{
            .name = "rle-133005",
            .shape = .rle,
            .size = 133005,
            .expected = &golden.dict_encode_rle_133005,
        },
        .{
            .name = "random-4096",
            .shape = .random,
            .size = 4096,
            .expected = &golden.dict_encode_random_4096,
        },
    };
    for (cases) |case| {
        const input = source[0..case.size];
        golden.fillShape(case.shape, input);
        const target = try testing.allocator.alloc(u8, maxCompressedLength(input.len));
        defer testing.allocator.free(target);
        const written = try compress(input, target, .{ .level = .@"1", .dict = trained });
        try testing.expectEqual(case.expected.len, written);
        try testing.expectEqualSlices(u8, case.expected, target[0..written]);
        // The CLI's frame decodes through our decoder with the dictionary.
        const plain = try testing.allocator.alloc(u8, input.len);
        defer testing.allocator.free(plain);
        internal.sentinel.fill(plain);
        const decoded = try decode.decompress(case.expected, plain, trained);
        try testing.expectEqual(input.len, decoded);
        try testing.expectEqualSlices(u8, input, plain[0..decoded]);
        try internal.sentinel.expect(plain, decoded);
    }
}

test "the with-dictionary fixtures the decode slice committed re-emit exactly" {
    // RFC 8878 §5 — the committed CLI frames for the corpus-shaped samples
    // (`dict_s00`, `dict_s01`, `dict_big`) over the trained dictionary and
    // the C's `zero-weight-dict`: our encoder reproduces each byte for byte.
    // The zero-weight dictionary is the promotion pin: its literals tree has
    // zero weights and its offsets table stops short of its alphabet, so
    // `ZSTD_loadCEntropy` promotes neither — and the frame still matches the
    // CLI's, which is what "degrade honestly" means (DE2, DD11).
    const cases = [_]struct {
        dict: []const u8,
        plain: []const u8,
        frame: []const u8,
    }{
        .{ .dict = golden.dict_trained, .plain = golden.dict_s00, .frame = golden.dict_frame_s00 },

        .{
            .dict = golden.dict_zero_weight,
            .plain = golden.dict_s00,
            .frame = golden.dict_frame_zw,
        },
        .{ .dict = golden.dict_trained, .plain = golden.dict_big, .frame = golden.dict_frame_big },
    };
    for (cases) |case| {
        const dict = try parseDictionary(case.dict);
        defer testing.allocator.destroy(dict);
        const target = try testing.allocator.alloc(u8, maxCompressedLength(case.plain.len));
        defer testing.allocator.free(target);
        const written = try compress(case.plain, target, .{ .level = .@"1", .dict = dict });
        try testing.expectEqualSlices(u8, case.frame, target[0..written]);
    }
}

test "the byte class at level 1 is Treeless literals and Repeat sequences" {
    // RFC 8878 §3.1.1.3.1.1 + §3.1.1.3.2.1 (DE9, the walked-live record in
    // docs/slop/research/dictionary-notes.md §3.5): a small source over a
    // CLI-trained dictionary emits Treeless literals (the dictionary's tree,
    // reused from block 0) and Repeat_Mode on all three alphabets while
    // nbSeq < 1000; a source past 1,000 sequences recomputes (FSE ×3), the
    // ladder's own gate.
    const trained = try parseDictionary(golden.dict_trained);
    defer testing.allocator.destroy(trained);
    const target = try testing.allocator.alloc(u8, maxCompressedLength(golden.dict_big.len));
    defer testing.allocator.free(target);

    const small = try compress(golden.dict_s00, target, .{ .level = .@"1", .dict = trained });
    const small_block = try firstBlock(target, small);
    try testing.expectEqual(literals.BlockType.treeless, small_block.literals_type);
    try testing.expectEqual(sequences.Mode.repeat, small_block.modes.literals_lengths);
    try testing.expectEqual(sequences.Mode.repeat, small_block.modes.offsets);
    try testing.expectEqual(sequences.Mode.repeat, small_block.modes.match_lengths);

    const big = try compress(golden.dict_big, target, .{ .level = .@"1", .dict = trained });
    const big_block = try firstBlock(target, big);
    try testing.expectEqual(literals.BlockType.treeless, big_block.literals_type);
    try testing.expectEqual(sequences.Mode.fse, big_block.modes.literals_lengths);
    try testing.expectEqual(sequences.Mode.fse, big_block.modes.offsets);
    try testing.expectEqual(sequences.Mode.fse, big_block.modes.match_lengths);
}

test "the Fibonacci histogram's deep literals tree round-trips" {
    // The literals of a shuffled Fibonacci-count input carry a histogram
    // whose unlimited Huffman tree is deeper than the 11-bit cap; the tree
    // builder flattens it (`huff0_compress`'s test pins the builder), and
    // the block round-trips through the landed decoder. This is the public
    // path the depth assert used to abort on.
    var source: [17710]u8 = undefined;
    var index: usize = 0;
    var previous: usize = 0;
    var current: usize = 1;
    var symbol: u8 = 'A';
    while (index < source.len) {
        const count = @min(current, source.len - index);
        fastmem.set(u8, source[index..][0..count], symbol);
        index += count;
        symbol += 1;
        const next = previous + current;
        previous = current;
        current = next;
    }
    // Shuffle deterministically (Fisher-Yates), so the literals keep the
    // Fibonacci histogram without being one long run.
    var rng: DefaultPrng = .init(0xF1B0);
    var position: usize = source.len;
    while (position > 1) {
        position -= 1;
        const swap = rng.random().uintLessThan(usize, position + 1);
        const byte = source[position];
        source[position] = source[swap];
        source[swap] = byte;
    }
    _ = try expectRoundTrip(&source);
}

/// The implemented levels 4-15, in order.
const lazy_levels = [_]Level{
    .@"4",  .@"5",  .@"6",  .@"7",  .@"8",  .@"9",
    .@"10", .@"11", .@"12", .@"13", .@"14", .@"15",
};

/// The implemented levels 16-19, in order: the `btultra2` band.
const high_levels = [_]Level{
    .@"16", .@"17", .@"18", .@"19",
};

/// Compress `source` at `level` through the allocator pump (the stack form
/// refuses these levels) into a fresh bound-sized target, decode it back
/// through the landed one-shot with the sentinel overrun check, and return the
/// frame's length.
fn expectAllocRoundTrip(level: Level, source: []const u8) !usize {
    const gpa = testing.allocator;
    const frame_buffer = try gpa.alloc(u8, maxCompressedLength(source.len));
    defer gpa.free(frame_buffer);
    const written = try compressAlloc(gpa, source, frame_buffer, .{ .level = level });
    try testing.expect(written <= frame_buffer.len);
    const plain = try gpa.alloc(u8, source.len + 64);
    defer gpa.free(plain);
    internal.sentinel.fill(plain);
    const decoded = try decode.decompress(frame_buffer[0..written], plain, null);
    try testing.expectEqual(source.len, decoded);
    try testing.expectEqualSlices(u8, source, plain[0..decoded]);
    try internal.sentinel.expect(plain, decoded);
    return written;
}

test "levels 4 through 15 round-trip through the landed decoder" {
    // RFC 8878 §3.1.1 — each level's frames decode to the source, byte for
    // byte, across the four `clevels.h` size classes and their boundaries,
    // with the sentinel overrun check.
    var source: [320 * 1024]u8 = undefined;
    const sizes = [_]usize{
        0,      1,      6,      7,      8,      31,    100,   255,
        256,    1024,   4096,   16384,  16385,  32768, 65536, 131072,
        131073, 200000, 262144, 262145, 300000,
    };
    for (lazy_levels) |level| {
        for ([_]golden.Shape{ .text, .rle, .random, .skewlit, .mixed, .words, .zeros }) |shape| {
            if (shape == .mixed or shape == .words or shape == .skewlit) {
                for ([_]usize{ 100, 4096, 16385, 131073, 300000 }) |size| {
                    golden.fillShape(shape, source[0..size]);
                    _ = try expectAllocRoundTrip(level, source[0..size]);
                }
            } else {
                for (sizes) |size| {
                    golden.fillShape(shape, source[0..size]);
                    _ = try expectAllocRoundTrip(level, source[0..size]);
                }
            }
        }
    }
}

test "levels 16 through 19 round-trip through the landed decoder" {
    // RFC 8878 §3.1.1 — the btultra2 band's frames decode to the source,
    // byte for byte, over the four `clevels.h` size classes and their
    // boundaries (including the two-pass first block and the post-sequence
    // splitter above the W17 gate), with the sentinel overrun check.
    var source: [300 * 1024]u8 = undefined;
    const text_sizes = [_]usize{
        0,     7,     8,     100,    1024,   4096,   16384,
        16385, 65536, 65537, 131072, 131073, 262144, 262145,
    };
    const shape_sizes = [_]usize{ 4096, 16385, 65537, 131073, 262145 };
    for (high_levels) |level| {
        for (text_sizes) |size| {
            golden.fillShape(.text, source[0..size]);
            _ = try expectAllocRoundTrip(level, source[0..size]);
        }
        for ([_]golden.Shape{ .rle, .random, .mixed, .words }) |shape| {
            for (shape_sizes) |size| {
                golden.fillShape(shape, source[0..size]);
                _ = try expectAllocRoundTrip(level, source[0..size]);
            }
        }
    }
}

test "levels 4 through 15 frames are the CLI's own bytes" {
    // RFC 8878 §3.1 — the whole emission, header through trailer, against
    // the pinned CLI v1.5.7's file-form frames (`golden.zig`'s
    // `encode4_*` .. `encode12_*` groups): the tiny class, the exact
    // <= 16-KiB, <= 128-KiB, and <= 256-KiB boundaries and shoulders, the
    // default class start, and the rle shape across the second block class.
    // Each CLI frame decodes back through our decoder to the input.
    const gpa = testing.allocator;
    const targets = [_]struct {
        text_100: []const u8,
        text_16384: []const u8,
        text_16385: []const u8,
        text_131072: []const u8,
        text_131073: []const u8,
        text_262144: []const u8,
        text_262145: []const u8,
        rle_133005: []const u8,
    }{
        .{
            .text_100 = &golden.encode4_text_100,
            .text_16384 = &golden.encode4_text_16384,
            .text_16385 = &golden.encode4_text_16385,
            .text_131072 = &golden.encode4_text_131072,
            .text_131073 = &golden.encode4_text_131073,
            .text_262144 = &golden.encode4_text_262144,
            .text_262145 = &golden.encode4_text_262145,
            .rle_133005 = &golden.encode4_rle_133005,
        },
        .{
            .text_100 = &golden.encode5_text_100,
            .text_16384 = &golden.encode5_text_16384,
            .text_16385 = &golden.encode5_text_16385,
            .text_131072 = &golden.encode5_text_131072,
            .text_131073 = &golden.encode5_text_131073,
            .text_262144 = &golden.encode5_text_262144,
            .text_262145 = &golden.encode5_text_262145,
            .rle_133005 = &golden.encode5_rle_133005,
        },
        .{
            .text_100 = &golden.encode6_text_100,
            .text_16384 = &golden.encode6_text_16384,
            .text_16385 = &golden.encode6_text_16385,
            .text_131072 = &golden.encode6_text_131072,
            .text_131073 = &golden.encode6_text_131073,
            .text_262144 = &golden.encode6_text_262144,
            .text_262145 = &golden.encode6_text_262145,
            .rle_133005 = &golden.encode6_rle_133005,
        },
        .{
            .text_100 = &golden.encode7_text_100,
            .text_16384 = &golden.encode7_text_16384,
            .text_16385 = &golden.encode7_text_16385,
            .text_131072 = &golden.encode7_text_131072,
            .text_131073 = &golden.encode7_text_131073,
            .text_262144 = &golden.encode7_text_262144,
            .text_262145 = &golden.encode7_text_262145,
            .rle_133005 = &golden.encode7_rle_133005,
        },
        .{
            .text_100 = &golden.encode8_text_100,
            .text_16384 = &golden.encode8_text_16384,
            .text_16385 = &golden.encode8_text_16385,
            .text_131072 = &golden.encode8_text_131072,
            .text_131073 = &golden.encode8_text_131073,
            .text_262144 = &golden.encode8_text_262144,
            .text_262145 = &golden.encode8_text_262145,
            .rle_133005 = &golden.encode8_rle_133005,
        },
        .{
            .text_100 = &golden.encode9_text_100,
            .text_16384 = &golden.encode9_text_16384,
            .text_16385 = &golden.encode9_text_16385,
            .text_131072 = &golden.encode9_text_131072,
            .text_131073 = &golden.encode9_text_131073,
            .text_262144 = &golden.encode9_text_262144,
            .text_262145 = &golden.encode9_text_262145,
            .rle_133005 = &golden.encode9_rle_133005,
        },
        .{
            .text_100 = &golden.encode10_text_100,
            .text_16384 = &golden.encode10_text_16384,
            .text_16385 = &golden.encode10_text_16385,
            .text_131072 = &golden.encode10_text_131072,
            .text_131073 = &golden.encode10_text_131073,
            .text_262144 = &golden.encode10_text_262144,
            .text_262145 = &golden.encode10_text_262145,
            .rle_133005 = &golden.encode10_rle_133005,
        },
        .{
            .text_100 = &golden.encode11_text_100,
            .text_16384 = &golden.encode11_text_16384,
            .text_16385 = &golden.encode11_text_16385,
            .text_131072 = &golden.encode11_text_131072,
            .text_131073 = &golden.encode11_text_131073,
            .text_262144 = &golden.encode11_text_262144,
            .text_262145 = &golden.encode11_text_262145,
            .rle_133005 = &golden.encode11_rle_133005,
        },
        .{
            .text_100 = &golden.encode12_text_100,
            .text_16384 = &golden.encode12_text_16384,
            .text_16385 = &golden.encode12_text_16385,
            .text_131072 = &golden.encode12_text_131072,
            .text_131073 = &golden.encode12_text_131073,
            .text_262144 = &golden.encode12_text_262144,
            .text_262145 = &golden.encode12_text_262145,
            .rle_133005 = &golden.encode12_rle_133005,
        },
        .{
            .text_100 = &golden.encode13_text_100,
            .text_16384 = &golden.encode13_text_16384,
            .text_16385 = &golden.encode13_text_16385,
            .text_131072 = &golden.encode13_text_131072,
            .text_131073 = &golden.encode13_text_131073,
            .text_262144 = &golden.encode13_text_262144,
            .text_262145 = &golden.encode13_text_262145,
            .rle_133005 = &golden.encode13_rle_133005,
        },
        .{
            .text_100 = &golden.encode14_text_100,
            .text_16384 = &golden.encode14_text_16384,
            .text_16385 = &golden.encode14_text_16385,
            .text_131072 = &golden.encode14_text_131072,
            .text_131073 = &golden.encode14_text_131073,
            .text_262144 = &golden.encode14_text_262144,
            .text_262145 = &golden.encode14_text_262145,
            .rle_133005 = &golden.encode14_rle_133005,
        },
        .{
            .text_100 = &golden.encode15_text_100,
            .text_16384 = &golden.encode15_text_16384,
            .text_16385 = &golden.encode15_text_16385,
            .text_131072 = &golden.encode15_text_131072,
            .text_131073 = &golden.encode15_text_131073,
            .text_262144 = &golden.encode15_text_262144,
            .text_262145 = &golden.encode15_text_262145,
            .rle_133005 = &golden.encode15_rle_133005,
        },
        .{
            .text_100 = &golden.encode16_text_100,
            .text_16384 = &golden.encode16_text_16384,
            .text_16385 = &golden.encode16_text_16385,
            .text_131072 = &golden.encode16_text_131072,
            .text_131073 = &golden.encode16_text_131073,
            .text_262144 = &golden.encode16_text_262144,
            .text_262145 = &golden.encode16_text_262145,
            .rle_133005 = &golden.encode16_rle_133005,
        },
        .{
            .text_100 = &golden.encode17_text_100,
            .text_16384 = &golden.encode17_text_16384,
            .text_16385 = &golden.encode17_text_16385,
            .text_131072 = &golden.encode17_text_131072,
            .text_131073 = &golden.encode17_text_131073,
            .text_262144 = &golden.encode17_text_262144,
            .text_262145 = &golden.encode17_text_262145,
            .rle_133005 = &golden.encode17_rle_133005,
        },
        .{
            .text_100 = &golden.encode18_text_100,
            .text_16384 = &golden.encode18_text_16384,
            .text_16385 = &golden.encode18_text_16385,
            .text_131072 = &golden.encode18_text_131072,
            .text_131073 = &golden.encode18_text_131073,
            .text_262144 = &golden.encode18_text_262144,
            .text_262145 = &golden.encode18_text_262145,
            .rle_133005 = &golden.encode18_rle_133005,
        },
        .{
            .text_100 = &golden.encode19_text_100,
            .text_16384 = &golden.encode19_text_16384,
            .text_16385 = &golden.encode19_text_16385,
            .text_131072 = &golden.encode19_text_131072,
            .text_131073 = &golden.encode19_text_131073,
            .text_262144 = &golden.encode19_text_262144,
            .text_262145 = &golden.encode19_text_262145,
            .rle_133005 = &golden.encode19_rle_133005,
        },
    };
    var source: [270 * 1024]u8 = undefined;
    for (lazy_levels ++ high_levels, targets) |level, expected| {
        const cases = [_]struct { shape: golden.Shape, size: usize, bytes: []const u8 }{
            .{ .shape = .text, .size = 100, .bytes = expected.text_100 },
            .{ .shape = .text, .size = 16384, .bytes = expected.text_16384 },
            .{ .shape = .text, .size = 16385, .bytes = expected.text_16385 },
            .{ .shape = .text, .size = 131072, .bytes = expected.text_131072 },
            .{ .shape = .text, .size = 131073, .bytes = expected.text_131073 },
            .{ .shape = .text, .size = 262144, .bytes = expected.text_262144 },
            .{ .shape = .text, .size = 262145, .bytes = expected.text_262145 },
            .{ .shape = .rle, .size = 133005, .bytes = expected.rle_133005 },
        };
        for (cases) |case| {
            const input = source[0..case.size];
            golden.fillShape(case.shape, input);
            const target = try gpa.alloc(u8, maxCompressedLength(input.len));
            defer gpa.free(target);
            const written = try compressAlloc(gpa, input, target, .{ .level = level });
            try testing.expectEqual(case.bytes.len, written);
            try testing.expectEqualSlices(u8, case.bytes, target[0..written]);
            const plain = try gpa.alloc(u8, input.len + 64);
            defer gpa.free(plain);
            internal.sentinel.fill(plain);
            const decoded = try decode.decompress(case.bytes, plain, null);
            try testing.expectEqual(input.len, decoded);
            try testing.expectEqualSlices(u8, input, plain[0..decoded]);
            try internal.sentinel.expect(plain, decoded);
        }
    }
}

test "levels 11 and 12 pin the btopt rich-shape anchors" {
    // RFC 8878 §3.1 — the whole emission, header through trailer, for the
    // words shape at 4096 B: the <= 16-KiB class's `btopt` optimal parser
    // at level 11 (minMatch 4) and level 12 (minMatch 3 with the HC3 table),
    // against the pinned CLI v1.5.7's file-form frames.
    const gpa = testing.allocator;
    var source: [4096]u8 = undefined;
    golden.fillShape(.words, &source);
    const target = try gpa.alloc(u8, maxCompressedLength(source.len));
    defer gpa.free(target);
    const cases = [_]struct { level: Level, bytes: []const u8 }{
        .{ .level = .@"11", .bytes = &golden.encode11_words_4096 },
        .{ .level = .@"12", .bytes = &golden.encode12_words_4096 },
    };
    for (cases) |case| {
        const written = try compressAlloc(gpa, &source, target, .{ .level = case.level });
        try testing.expectEqual(case.bytes.len, written);
        try testing.expectEqualSlices(u8, case.bytes, target[0..written]);
        const plain = try gpa.alloc(u8, source.len + 64);
        defer gpa.free(plain);
        internal.sentinel.fill(plain);
        const decoded = try decode.decompress(case.bytes, plain, null);
        try testing.expectEqual(source.len, decoded);
        try testing.expectEqualSlices(u8, &source, plain[0..decoded]);
        try internal.sentinel.expect(plain, decoded);
    }
}

test "levels 13 through 19 pin the btultra and post-splitter anchors" {
    // RFC 8878 §3.1.1.2 — the whole emission for the CLI's levels 13-19 on
    // the two rich anchors: the words shape at 4096 B (the <= 16-KiB
    // `btultra`/`btultra2` class: fractional price weights, the extra literal
    // lookahead, the Huffman optimal-depth search, and from level 16 the
    // two-pass first block) and at 65537 B (one byte past the 64 KiB W17
    // gate, where the post-sequence block splitter emits several blocks from
    // one parser block and reconciles the repeat offsets). Both decode back
    // through our decoder with the sentinel overrun check.
    const gpa = testing.allocator;
    var source: [65537]u8 = undefined;
    const target = try gpa.alloc(u8, maxCompressedLength(source.len));
    defer gpa.free(target);
    const cases = [_]struct { level: Level, small: []const u8, split: []const u8 }{
        .{
            .level = .@"13",
            .small = &golden.encode13_words_4096,
            .split = golden.encode13_words_65537,
        },
        .{
            .level = .@"14",
            .small = &golden.encode14_words_4096,
            .split = golden.encode14_words_65537,
        },
        .{
            .level = .@"15",
            .small = &golden.encode15_words_4096,
            .split = golden.encode15_words_65537,
        },
        .{
            .level = .@"16",
            .small = &golden.encode16_words_4096,
            .split = golden.encode16_words_65537,
        },
        .{
            .level = .@"17",
            .small = &golden.encode17_words_4096,
            .split = golden.encode17_words_65537,
        },
        .{
            .level = .@"18",
            .small = &golden.encode18_words_4096,
            .split = golden.encode18_words_65537,
        },
        .{
            .level = .@"19",
            .small = &golden.encode19_words_4096,
            .split = golden.encode19_words_65537,
        },
    };
    for (cases) |case| {
        for ([_]struct { size: usize, bytes: []const u8 }{
            .{ .size = 4096, .bytes = case.small },
            .{ .size = 65537, .bytes = case.split },
        }) |anchor| {
            const input = source[0..anchor.size];
            golden.fillShape(.words, input);
            const written = try compressAlloc(gpa, input, target, .{ .level = case.level });
            try testing.expectEqual(anchor.bytes.len, written);
            try testing.expectEqualSlices(u8, anchor.bytes, target[0..written]);
            const plain = try gpa.alloc(u8, input.len + 64);
            defer gpa.free(plain);
            internal.sentinel.fill(plain);
            const decoded = try decode.decompress(anchor.bytes, plain, null);
            try testing.expectEqual(input.len, decoded);
            try testing.expectEqualSlices(u8, input, plain[0..decoded]);
            try internal.sentinel.expect(plain, decoded);
            if (anchor.size == 65537) {
                // The post-sequence splitter cut this parser block into
                // several emitted blocks (the frame is not one block).
                const header = try frame.parseHeader(anchor.bytes[frame.magic_len..]);
                var cursor = frame.magic_len + header.bytes_consumed;
                var block_count: usize = 0;
                while (true) {
                    const block_header = try block.parseHeader(anchor.bytes[cursor..]);
                    cursor += block.block_header_len;
                    cursor += switch (block_header.block_type) {
                        .raw, .compressed => block.contentLength(block_header),
                        .rle => 1,
                        .reserved => unreachable,
                    };
                    block_count += 1;
                    if (block_header.last_block) break;
                }
                try testing.expect(block_count > 1);
            }
        }
    }
}

test "the level-12 buffer serves every lower implemented level" {
    // The level-capacity contract: `Buffer(.@"12")` holds the worst tables
    // among levels <= 12, so it runs a runtime level-4 (dfast H18/C18) or
    // level-11 (btopt) frame as well as level 12. Every frame matches the
    // allocator pump's bytes, byte for byte.
    const gpa = testing.allocator;
    var source: [16384]u8 = undefined;
    golden.fillShape(.words, &source);
    const buffer = try gpa.create(Buffer(.@"12"));
    defer gpa.destroy(buffer);
    const expected = try gpa.alloc(u8, maxCompressedLength(source.len));
    defer gpa.free(expected);
    const actual = try gpa.alloc(u8, maxCompressedLength(source.len));
    defer gpa.free(actual);
    inline for (.{ .@"4", .@"9", .@"10", .@"11", .@"12" }) |level| {
        const expected_len = try compressAlloc(gpa, &source, expected, .{ .level = level });
        const actual_len = try compressBuffered(
            .@"12",
            &source,
            actual,
            buffer,
            .{ .level = level },
        );
        try testing.expectEqual(expected_len, actual_len);
        try testing.expectEqualSlices(u8, expected[0..expected_len], actual[0..actual_len]);
    }
}

test "the level-15 buffer serves row, chain, and optimal levels" {
    // The level-capacity contract: `Buffer(.@"15")` holds the worst tables
    // among levels <= 15 and overlays the row matcher's tag rows on the
    // chain table storage (one frame runs one strategy). A row class
    // (level 8), a btlazy2 class (level 12), and the optimal-parser levels
    // (13-15) all run from the one buffer and produce the allocator pump's
    // bytes, byte for byte.
    const gpa = testing.allocator;
    var source: [16385]u8 = undefined;
    golden.fillShape(.words, &source);
    const buffer = try gpa.create(Buffer(.@"15"));
    defer gpa.destroy(buffer);
    const expected = try gpa.alloc(u8, maxCompressedLength(source.len));
    defer gpa.free(expected);
    const actual = try gpa.alloc(u8, maxCompressedLength(source.len));
    defer gpa.free(actual);
    inline for (.{ .@"8", .@"12", .@"13", .@"14", .@"15" }) |level| {
        const expected_len = try compressAlloc(gpa, &source, expected, .{ .level = level });
        const actual_len = try compressBuffered(
            .@"15",
            &source,
            actual,
            buffer,
            .{ .level = level },
        );
        try testing.expectEqual(expected_len, actual_len);
        try testing.expectEqualSlices(u8, expected[0..expected_len], actual[0..actual_len]);
    }
}

test "the level-19 buffer serves the pooled levels and lower strategies" {
    // The pooled capacity from level 16 on: `Buffer(.@"19")` holds the
    // 5<<22-word table pool and must serve every lower level too — a row
    // strategy (level 8, long + tag bytes), btlazy2 (level 15, long + small
    // chain), and the optimal parser's btopt/btultra/btultra2 rows
    // (levels 16-19) — all producing the allocator pump's bytes byte for
    // byte.
    const gpa = testing.allocator;
    var source: [16385]u8 = undefined;
    golden.fillShape(.words, &source);
    const buffer = try gpa.create(Buffer(.@"19"));
    defer gpa.destroy(buffer);
    const expected = try gpa.alloc(u8, maxCompressedLength(source.len));
    defer gpa.free(expected);
    const actual = try gpa.alloc(u8, maxCompressedLength(source.len));
    defer gpa.free(actual);
    inline for (.{ .@"8", .@"12", .@"15", .@"16", .@"17", .@"18", .@"19" }) |level| {
        const expected_len = try compressAlloc(gpa, &source, expected, .{ .level = level });
        const actual_len = try compressBuffered(
            .@"19",
            &source,
            actual,
            buffer,
            .{ .level = level },
        );
        try testing.expectEqual(expected_len, actual_len);
        try testing.expectEqualSlices(u8, expected[0..expected_len], actual[0..actual_len]);
    }
}

test "levels 4 through 19 refuse the stack form and dictionaries" {
    const gpa = testing.allocator;
    var source: [1024]u8 = undefined;
    golden.fillShape(.text, &source);
    var target: [2048]u8 = undefined;
    const raw = try initRawDictionary("dictionary");
    defer gpa.destroy(raw);
    for (lazy_levels ++ high_levels) |level| {
        try testing.expectError(
            error.BufferRequired,
            compress(&source, &target, .{ .level = level }),
        );
        try testing.expectError(
            error.DictionaryUnsupported,
            compressAlloc(gpa, &source, &target, .{
                .level = level,
                .dict = raw,
            }),
        );
    }
}
