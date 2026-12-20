//! The zstd encoder's greedy, lazy, lazy2, and btlazy2 match finders — the
//! C's `ZSTD_compressBlock_lazy_generic` (`zstd_lazy.c:1516-1780`) over the
//! hash-chain (`ZSTD_HcFindBestMatch`), row-hash (`ZSTD_RowFindBestMatch`),
//! and btlazy2 binary-tree (`ZSTD_BtFindBestMatch` over the DUBT tables)
//! searches. Levels 4-10 use them by size class: greedy is `depth = 0`,
//! lazy `depth = 1`, lazy2 and btlazy2 `depth = 2`; greedy through lazy2
//! pick the row matcher when the adjusted window log is above 14 and the
//! hash chain otherwise (`ZSTD_resolveRowMatchFinderMode`,
//! `zstd_compress.c:238-245`).
//!
//! Table entries are *virtual* indices — the slice position plus
//! `ZSTD_WINDOW_START_INDEX` (2) — exactly the C's `ip - window.base`
//! coordinates for a one-shot whose base sits two bytes in front of the
//! source. Keeping the C's numbering makes 0 "never written" and 1
//! btlazy2's `ZSTD_DUBT_UNSORTED_MARK` distinct from every real position,
//! and makes the hash, chain, and tree slot arithmetic identical to the C.
//! Candidates, offsets, and window floors all convert back to slice
//! positions; the emitted offsets are differences, so the shift cancels.
//!
//! The row matcher's hash is salted (`ZSTD_hashPtrSalted`) with the fresh
//! frame's constant `0x835892b4bb2cae74` (`ZSTD_advanceHashSalt` from a
//! zeroed state, `zstd_compress.c:1971-1981`). A frame is one fresh context
//! here, so the salt is fixed; dictionary frames use salt 0 and are refused
//! above level 3 (see `encode.Error.DictionaryUnsupported`).
//!
//! Format: docs/specs/rfc8878-zstd.txt §3.1.1.4 (offsets), §3.1.1.5
//! (the repeat offsets).
//! Lineage: facebook/zstd v1.5.7 `zstd_lazy.c`; attribution in
//! THIRD_PARTY.md.

const std = @import("std");
const assert = std.debug.assert;

const match_compress = @import("match_compress.zig");
const count = match_compress.count;
const hashAt = match_compress.hashAt;
const Params = match_compress.Params;
const read32 = match_compress.read32;
const read64 = match_compress.read64;
const Store = match_compress.Store;

/// `ZSTD_WINDOW_START_INDEX` (`zstd_compress_internal.h:266`): fresh
/// positions start at 2, leaving 0 as the empty slot and 1 as the btlazy2
/// unsorted mark.
const window_start_index: u32 = 2;

/// `ZSTD_DUBT_UNSORTED_MARK` (`zstd_compress_internal.h:34`): the marker a
/// freshly inserted binary-tree node's sort mark carries until it is sorted.
const dubl_unsorted_mark: u32 = 1;

/// `ZSTD_ROW_HASH_TAG_BITS` (`zstd_compress_internal.h:269`): the low 8 bits
/// of a row hash are the tag byte.
const row_tag_bits: u5 = 8;
const row_tag_mask: u32 = (1 << row_tag_bits) - 1;

/// `ZSTD_ROW_HASH_CACHE_SIZE` (`zstd_compress_internal.h:270`): the row
/// matcher's trailing margin is 8 bytes of hash cache plus the 8-byte hash
/// read (`zstd_lazy.c:1522`).
const row_hash_cache_size: usize = 8;

/// `ZSTD_hashPtrSalted`'s primes (`zstd_compress_internal.h:930-948`).
const prime4bytes: u32 = 2654435761;
const prime5bytes: u64 = 889523592379;
const prime6bytes: u64 = 227718039650203;

/// `ZSTD_bitmix` (`zstd_compress.c:1971-1978`) for the fresh frame's salt:
/// `bitmix(0, 8) ^ bitmix(0, 4) = 0x835892b4bb2cae74`.
pub const fresh_hash_salt: u64 = 0x835892b4bb2cae74;

/// `HASH_READ_SIZE` (`zstd_compress_internal.h:33`): the bytes a hash reads.
const hash_read_size: usize = match_compress.hash_read_size;

/// `kSearchStrength` (`zstd_compress_internal.h:32`): the miss loop skips
/// `((ip - anchor) >> 8) + 1` bytes, and a step above 8 arms lazy skipping.
const search_strength: u6 = 8;
const lazy_skipping_step: usize = 8;

/// The frame's mutable lazy-finder state: how far the tables' insertions
/// have reached (`ZSTD_MatchState_t.nextToUpdate`, a virtual index), and the
/// per-position lazy-skipping flag (`ms->lazySkipping`).
pub const State = struct {
    next_to_update: u32,
    lazy_skipping: bool,

    /// A fresh frame's finder state: the first position to insert is
    /// `ZSTD_WINDOW_START_INDEX`, and lazy skipping is off.
    pub const init: State = .{
        .next_to_update = window_start_index,
        .lazy_skipping = false,
    };

    /// Rebase the state on a slice slide of `slide` bytes: the C's
    /// `ZSTD_reduceIndex` tail and overflow correction
    /// (`zstd_compress.c:4526-4541`).
    pub fn rebase(state: *State, slide: usize) void {
        const drop: u32 = @intCast(slide);
        if (state.next_to_update < drop) {
            state.next_to_update = 0;
        } else {
            state.next_to_update -= drop;
        }
    }
};

/// A match found by a search: its length (may be below 4 — the caller
/// treats `length < 4` as no match) and the wire offset value
/// (`OFFSET_TO_OFFBASE`), left at the C's 999999999 sentinel when none.
const Found = struct {
    length: usize,
    off_base: u32,
};

/// The C's no-match sentinel for `offBasePtr` (`zstd_lazy.c:1588`).
const no_off_base: u32 = 999_999_999;

const Method = enum { chain, row, tree };

/// One block's finder context: the slice, its block window, the parameters,
/// the tables, and the frame's insertion state.
const Ctx = struct {
    source: []const u8,
    iend: usize,
    params: Params,
    hash_table: []u32,
    chain_table: []u32,
    tag_table: []u8,
    state: *State,
    window_size: u32,
    block_low_v: u32,
    mls: u3,
    row_log: u5,

    /// The C's `curr = (U32)(ip - base)`: slice position plus two.
    inline fn virt(position: usize) u32 {
        return @intCast(position + window_start_index);
    }

    /// The slice position of a virtual index.
    inline fn pos(index: u32) usize {
        assert(index >= window_start_index);
        return index - window_start_index;
    }

    /// `ZSTD_getLowestMatchIndex` for a no-dictionary frame
    /// (`zstd_compress_internal.h:1389-1406`): `window.lowLimit` is the
    /// block-start floor, and the search's own window pulls it forward as
    /// the scan position advances.
    inline fn searchLowLimit(ctx: *const Ctx, current_v: u32) u32 {
        assert(current_v >= ctx.block_low_v);
        if (current_v - ctx.block_low_v > ctx.window_size) {
            return current_v - ctx.window_size;
        }
        return ctx.block_low_v;
    }

    /// The lowest match position (slice offset) for the block's window,
    /// the C's `prefixLowest` pointer in a no-dictionary frame.
    inline fn prefixLowest(ctx: *const Ctx) usize {
        return ctx.block_low_v - window_start_index;
    }

    /// The largest repeat offset still addressable at the block's first
    /// search position.
    inline fn maxRep(ctx: *const Ctx, first_v: u32) u32 {
        const lowest = ctx.searchLowLimit(first_v);
        return first_v - lowest;
    }
};

/// `ZSTD_hashPtrSalted` for the row matcher's runtime width (`mls` 4-6):
/// the salted hash, whose high `row_hash_log` bits pick the row and whose
/// low 8 are the tag (`zstd_compress_internal.h:948-961`).
inline fn hashSalted(
    comptime mls: u3,
    source: []const u8,
    position: usize,
    hash_bits: u6,
    salt: u64,
) usize {
    assert(position + hash_read_size <= source.len);
    const word = read64(source, position);
    const shift64: u6 = @intCast(64 - @as(u7, hash_bits));
    return switch (mls) {
        4 => @intCast(((read32(source, position) *% prime4bytes) ^
            @as(u32, @truncate(salt))) >> @intCast(32 - @as(u7, hash_bits))),
        5 => @intCast((((word << 24) *% prime5bytes) ^ salt) >> shift64),
        6 => @intCast((((word << 16) *% prime6bytes) ^ salt) >> shift64),
        else => unreachable,
    };
}

/// `ZSTD_row_nextIndex` (`zstd_lazy.c:788-794`): advance a row's circular
/// insertion slot backwards from 1..rowMask, keeping the head in the row's
/// first tag byte.
inline fn rowNextIndex(tag_row: []u8, row_mask: u32) u32 {
    const next: u32 = ((@as(u32, tag_row[0]) -% 1) & row_mask);
    const wrapped: u32 = if (next == 0) row_mask else next;
    tag_row[0] = @intCast(wrapped);
    return wrapped;
}

/// `ZSTD_row_update_internalImpl` (`zstd_lazy.c:895-916`): insert the
/// virtual positions `[start, end)` into the row table and tag table,
/// hashing with the salted row hash.
fn rowUpdateImpl(comptime mls: u3, ctx: *const Ctx, start: u32, end: u32, row_log: u5) void {
    const row_mask: u32 = (@as(u32, 1) << row_log) - 1;
    const hash_log: u6 = ctx.params.hash_log - @as(u6, row_log);
    const tag_bits: u6 = hash_log + row_tag_bits;
    var index = start;
    while (index < end) : (index += 1) {
        const hash = hashSalted(
            mls,
            ctx.source,
            index - window_start_index,
            tag_bits,
            fresh_hash_salt,
        );
        const rel_row: usize = @as(usize, @intCast(hash >> @intCast(row_tag_bits))) << row_log;
        const row = ctx.hash_table[rel_row..][0..(@as(usize, 1) << row_log)];
        const tag_row = ctx.tag_table[rel_row..][0..(@as(usize, 1) << row_log)];
        const slot = rowNextIndex(tag_row, row_mask);
        tag_row[slot] = @intCast(hash & row_tag_mask);
        row[slot] = index;
    }
}

/// `ZSTD_row_update_internal` (`zstd_lazy.c:922-946`): catch the row
/// table up to the search position, skipping the middle of a long gap
/// (only the first 96 and last 32 positions are inserted when the gap
/// exceeds 384 bytes).
fn rowUpdateInternal(comptime mls: u3, ctx: *const Ctx, ip_position: usize, row_log: u5) void {
    var index = ctx.state.next_to_update;
    const target = Ctx.virt(ip_position);
    assert(target >= index);
    if (target - index > 384) {
        rowUpdateImpl(mls, ctx, index, index + 96, row_log);
        index = target - 32;
    }
    rowUpdateImpl(mls, ctx, index, target, row_log);
    ctx.state.next_to_update = target;
}

/// The row search (`ZSTD_RowFindBestMatch`, `zstd_lazy.c:1141-1320`) for a
/// no-dictionary frame, specialized on `mls` and the row width.
fn searchRow(
    comptime mls: u3,
    comptime row_log: u5,
    ctx: *Ctx,
    ip_position: usize,
) Found {
    const row_entries: usize = @as(usize, 1) << row_log;
    const row_mask: u32 = @intCast(row_entries - 1);
    const hash_log: u6 = ctx.params.hash_log - @as(u6, row_log);
    const tag_bits: u6 = hash_log + row_tag_bits;
    const target = Ctx.virt(ip_position);
    const low_limit = ctx.searchLowLimit(target);

    var hash: usize = undefined;
    if (!ctx.state.lazy_skipping) {
        rowUpdateInternal(mls, ctx, ip_position, row_log);
        hash = hashSalted(mls, ctx.source, ip_position, tag_bits, fresh_hash_salt);
    } else {
        hash = hashSalted(mls, ctx.source, ip_position, tag_bits, fresh_hash_salt);
        ctx.state.next_to_update = target;
    }

    const rel_row: usize = @as(usize, @intCast(hash >> @intCast(row_tag_bits))) << row_log;
    const row = ctx.hash_table[rel_row..][0..row_entries];
    const tag_row = ctx.tag_table[rel_row..][0..row_entries];
    const tag: u8 = @intCast(hash & row_tag_mask);
    const head: u32 = @as(u32, tag_row[0]) & row_mask;
    const capped_search_log: u32 = @min(@as(u32, ctx.params.search_log), @as(u32, row_log));
    var nb_attempts: u32 = @as(u32, 1) << @intCast(capped_search_log);

    // `ZSTD_row_getMatchMask`: compare all row bytes against the tag at
    // once, then rotate right by the head so the bits read newest-first
    // from the head around the circular row.
    const TagVector = @Vector(row_entries, u8);
    const tag_vector: TagVector = @splat(tag);
    const row_vector: TagVector = tag_row[0..row_entries].*;
    const FieldMask = @Int(.unsigned, row_entries);
    const raw_mask: FieldMask = @bitCast(row_vector == tag_vector);
    var matches: FieldMask = if (head == 0)
        raw_mask
    else
        (raw_mask >> @intCast(head)) |
            (raw_mask << @intCast(row_entries - @as(usize, @intCast(head))));

    var match_buffer: [row_entries]u32 = undefined;
    var num_matches: usize = 0;
    while (matches != 0 and nb_attempts > 0) {
        const bit: u32 = @ctz(matches);
        matches &= matches - 1;
        const match_pos: u32 = ((head + bit) & row_mask);
        if (match_pos == 0) continue;
        const match_index = row[match_pos];
        if (match_index < low_limit) break;
        match_buffer[num_matches] = match_index;
        num_matches += 1;
        nb_attempts -= 1;
    }

    // Insert the current position at the row head.
    const slot = rowNextIndex(tag_row, row_mask);
    tag_row[slot] = tag;
    row[slot] = ctx.state.next_to_update;
    ctx.state.next_to_update += 1;

    var ml: usize = 3;
    var off_base: u32 = no_off_base;
    for (match_buffer[0..num_matches]) |match_index| {
        assert(match_index < target);
        const match_pos = Ctx.pos(match_index);
        var current_ml: usize = 0;
        assert(ip_position + ml >= 3);
        const ip_probe = ip_position + ml - 3;
        const match_probe = match_pos + ml - 3;
        if (read32(ctx.source, match_probe) == read32(ctx.source, ip_probe)) {
            current_ml = count(ctx.source, ip_position, match_pos, ctx.iend);
        }
        if (current_ml > ml) {
            ml = current_ml;
            off_base = target - match_index + 3;
            if (ip_position + current_ml == ctx.iend) break;
        }
    }
    return .{ .length = ml, .off_base = off_base };
}

/// `ZSTD_HcFindBestMatch` (`zstd_lazy.c:667-777`) for a no-dictionary
/// frame, specialized on `mls`.
fn searchChain(comptime mls: u3, ctx: *Ctx, ip_position: usize) Found {
    const target = Ctx.virt(ip_position);
    const low_limit = ctx.searchLowLimit(target);
    const hash_log = ctx.params.hash_log;
    const chain_log = ctx.params.chain_log;
    const chain_size: u32 = @as(u32, 1) << @intCast(chain_log);
    const chain_mask: u32 = chain_size - 1;
    const min_chain: u32 = if (target > chain_size) target - chain_size else 0;

    // `ZSTD_insertAndFindFirstIndex_internal`: catch the chain up to ip
    // (exclusive); in lazy-skipping mode insert only one position and stop.
    var index = ctx.state.next_to_update;
    while (index < target) {
        const hash = hashAt(ctx.source, index - window_start_index, hash_log, mls);
        ctx.chain_table[index & chain_mask] = ctx.hash_table[hash];
        ctx.hash_table[hash] = index;
        index += 1;
        if (ctx.state.lazy_skipping) break;
    }
    ctx.state.next_to_update = target;
    const found_index = ctx.hash_table[hashAt(ctx.source, ip_position, hash_log, mls)];

    var nb_attempts: u32 = @as(u32, 1) << @intCast(ctx.params.search_log);
    var ml: usize = 3;
    var off_base: u32 = no_off_base;
    var match_index = found_index;
    while (match_index >= low_limit and nb_attempts > 0) : (nb_attempts -= 1) {
        var current_ml: usize = 0;
        assert(match_index < target);
        const match_pos = Ctx.pos(match_index);
        const ip_probe = ip_position + ml - 3;
        const match_probe = match_pos + ml - 3;
        if (read32(ctx.source, match_probe) == read32(ctx.source, ip_probe)) {
            current_ml = count(ctx.source, ip_position, match_pos, ctx.iend);
        }
        if (current_ml > ml) {
            ml = current_ml;
            off_base = target - match_index + 3;
            if (ip_position + current_ml == ctx.iend) break;
        }
        if (match_index <= min_chain) break;
        match_index = ctx.chain_table[@intCast(match_index & chain_mask)];
    }
    return .{ .length = ml, .off_base = off_base };
}

/// `ZSTD_updateDUBT` (`zstd_lazy.c:32-67`): insert the unsorted
/// binary-tree candidates from `nextToUpdate` up to `ip`.
fn updateDubt(comptime mls: u3, ctx: *const Ctx, ip_position: usize) void {
    const target = Ctx.virt(ip_position);
    const hash_log = ctx.params.hash_log;
    const bt_log: u5 = @intCast(ctx.params.chain_log - 1);
    const bt_mask: u32 = (@as(u32, 1) << bt_log) - 1;
    var index = ctx.state.next_to_update;
    assert(index >= ctx.block_low_v);
    while (index < target) : (index += 1) {
        const hash = hashAt(ctx.source, index - window_start_index, hash_log, mls);
        const match_index = ctx.hash_table[hash];
        const node: usize = 2 * @as(usize, @intCast(index & bt_mask));
        ctx.hash_table[hash] = index;
        ctx.chain_table[node] = match_index;
        ctx.chain_table[node + 1] = dubl_unsorted_mark;
    }
    ctx.state.next_to_update = target;
}

/// `ZSTD_insertDUBT1` (`zstd_lazy.c:74-170`): sort one already-inserted
/// but still unsorted position into the binary tree.
fn insertDubt1(ctx: *const Ctx, curr: u32, nb_compares_in: u32, bt_low: u32) void {
    const bt_log: u5 = @intCast(ctx.params.chain_log - 1);
    const bt_mask: u32 = (@as(u32, 1) << bt_log) - 1;
    const curr_node: usize = 2 * @as(usize, @intCast(curr & bt_mask));
    const ip_pos = Ctx.pos(curr);
    const window_valid = ctx.block_low_v;
    const window_low: u32 = if (curr - window_valid > ctx.window_size)
        curr - ctx.window_size
    else
        window_valid;
    var common_smaller: usize = 0;
    var common_larger: usize = 0;
    var smaller_ptr: *u32 = &ctx.chain_table[curr_node];
    var larger_ptr: *u32 = &ctx.chain_table[curr_node + 1];
    var match_index: u32 = smaller_ptr.*;
    var dummy: u32 = 0;
    var nb_compares = nb_compares_in;
    while (nb_compares > 0 and match_index > window_low) : (nb_compares -= 1) {
        const next_node: usize = 2 * @as(usize, @intCast(match_index & bt_mask));
        var match_length: usize = @min(common_smaller, common_larger);
        assert(match_index < curr);
        const match_pos = Ctx.pos(match_index);
        match_length += count(
            ctx.source,
            ip_pos + match_length,
            match_pos + match_length,
            ctx.iend,
        );
        if (ip_pos + match_length == ctx.iend) break;
        if (ctx.source[match_pos + match_length] < ctx.source[ip_pos + match_length]) {
            smaller_ptr.* = match_index;
            common_smaller = match_length;
            if (match_index <= bt_low) {
                smaller_ptr = &dummy;
                break;
            }
            smaller_ptr = &ctx.chain_table[next_node + 1];
            match_index = ctx.chain_table[next_node + 1];
        } else {
            larger_ptr.* = match_index;
            common_larger = match_length;
            if (match_index <= bt_low) {
                larger_ptr = &dummy;
                break;
            }
            larger_ptr = &ctx.chain_table[next_node];
            match_index = ctx.chain_table[next_node];
        }
    }
    smaller_ptr.* = 0;
    larger_ptr.* = 0;
}

/// `ZSTD_DUBT_findBestMatch` (`zstd_lazy.c:285-409`) for a no-dictionary
/// frame: sort the pending candidates, search the tree and the hash head,
/// update `nextToUpdate` past the match's tail, and return the best match.
fn dubtFindBestMatch(comptime mls: u3, ctx: *Ctx, ip_position: usize) Found {
    const target = Ctx.virt(ip_position);
    const hash_log = ctx.params.hash_log;
    const h = hashAt(ctx.source, ip_position, hash_log, mls);
    var match_index: u32 = ctx.hash_table[h];
    const lowest_valid = ctx.block_low_v;
    const window_low: u32 = if (target - lowest_valid > ctx.window_size)
        target - ctx.window_size
    else
        lowest_valid;
    const bt_log: u5 = @intCast(ctx.params.chain_log - 1);
    const bt_mask: u32 = (@as(u32, 1) << bt_log) - 1;
    const bt_low: u32 = if (bt_mask >= target) 0 else target - bt_mask;
    const unsort_limit: u32 = @max(bt_low, window_low);
    var next_candidate: usize = 2 * @as(usize, @intCast(match_index & bt_mask));
    var unsorted_mark: usize = next_candidate + 1;
    var nb_compares: u32 = @as(u32, 1) << @intCast(ctx.params.search_log);
    var nb_candidates = nb_compares;
    var previous_candidate: u32 = 0;

    while (match_index > unsort_limit and
        ctx.chain_table[unsorted_mark] == dubl_unsorted_mark and
        nb_candidates > 1)
    {
        ctx.chain_table[unsorted_mark] = previous_candidate;
        previous_candidate = match_index;
        match_index = ctx.chain_table[next_candidate];
        next_candidate = 2 * @as(usize, @intCast(match_index & bt_mask));
        unsorted_mark = next_candidate + 1;
        nb_candidates -= 1;
    }
    if (match_index > unsort_limit and
        ctx.chain_table[unsorted_mark] == dubl_unsorted_mark)
    {
        ctx.chain_table[next_candidate] = 0;
        ctx.chain_table[unsorted_mark] = 0;
    }
    match_index = previous_candidate;
    while (match_index != 0) {
        const next_ptr: usize = 2 * @as(usize, @intCast(match_index & bt_mask)) + 1;
        const next_index = ctx.chain_table[next_ptr];
        insertDubt1(ctx, match_index, nb_candidates, unsort_limit);
        match_index = next_index;
        nb_candidates += 1;
    }

    var common_smaller: usize = 0;
    var common_larger: usize = 0;
    const curr_node: usize = 2 * @as(usize, @intCast(target & bt_mask));
    var smaller_ptr: *u32 = &ctx.chain_table[curr_node];
    var larger_ptr: *u32 = &ctx.chain_table[curr_node + 1];
    var match_end_idx: u32 = target + 8 + 1;
    var dummy: u32 = 0;
    var best_length: usize = 0;
    var off_base: u32 = no_off_base;
    match_index = ctx.hash_table[h];
    ctx.hash_table[h] = target;
    while (nb_compares > 0 and match_index > window_low) : (nb_compares -= 1) {
        const next_node: usize = 2 * @as(usize, @intCast(match_index & bt_mask));
        const match_pos = Ctx.pos(match_index);
        var match_length: usize = @min(common_smaller, common_larger);
        match_length += count(
            ctx.source,
            ip_position + match_length,
            match_pos + match_length,
            ctx.iend,
        );
        if (match_length > best_length) {
            if (match_length > match_end_idx - match_index) {
                match_end_idx = match_index + @as(u32, @intCast(match_length));
            }
            const gain2: i32 = 4 * (@as(i32, @intCast(match_length)) -
                @as(i32, @intCast(best_length)));
            const gain1: i32 = @as(i32, @intCast(highBit(target - match_index + 1))) -
                @as(i32, @intCast(highBit(off_base)));
            if (gain2 > gain1) {
                best_length = match_length;
                off_base = target - match_index + 3;
            }
            if (ip_position + match_length == ctx.iend) break;
        }
        if (ctx.source[match_pos + match_length] < ctx.source[ip_position + match_length]) {
            smaller_ptr.* = match_index;
            common_smaller = match_length;
            if (match_index <= bt_low) {
                smaller_ptr = &dummy;
                break;
            }
            smaller_ptr = &ctx.chain_table[next_node + 1];
            match_index = ctx.chain_table[next_node + 1];
        } else {
            larger_ptr.* = match_index;
            common_larger = match_length;
            if (match_index <= bt_low) {
                larger_ptr = &dummy;
                break;
            }
            larger_ptr = &ctx.chain_table[next_node];
            match_index = ctx.chain_table[next_node];
        }
    }
    smaller_ptr.* = 0;
    larger_ptr.* = 0;
    ctx.state.next_to_update = match_end_idx - 8;
    return .{ .length = best_length, .off_base = off_base };
}

/// `ZSTD_BtFindBestMatch` (`zstd_lazy.c:417-428`): the skip check, the
/// unsorted-tail insertion, and the tree search.
fn searchTree(comptime mls: u3, ctx: *Ctx, ip_position: usize) Found {
    const target = Ctx.virt(ip_position);
    if (target < ctx.state.next_to_update) {
        return .{ .length = 0, .off_base = no_off_base };
    }
    updateDubt(mls, ctx, ip_position);
    return dubtFindBestMatch(mls, ctx, ip_position);
}

/// Dispatch a search on the frame's runtime `mls` (and row width).
fn searchAt(comptime method: Method, ctx: *Ctx, ip_position: usize) Found {
    const mls = ctx.mls;
    switch (method) {
        .chain => return switch (mls) {
            4 => searchChain(4, ctx, ip_position),
            5 => searchChain(5, ctx, ip_position),
            6 => searchChain(6, ctx, ip_position),
            else => unreachable,
        },
        .row => {
            const row_log = ctx.row_log;
            return switch (mls) {
                4 => switch (row_log) {
                    4 => searchRow(4, 4, ctx, ip_position),
                    5 => searchRow(4, 5, ctx, ip_position),
                    6 => searchRow(4, 6, ctx, ip_position),
                    else => unreachable,
                },
                5 => switch (row_log) {
                    4 => searchRow(5, 4, ctx, ip_position),
                    5 => searchRow(5, 5, ctx, ip_position),
                    6 => searchRow(5, 6, ctx, ip_position),
                    else => unreachable,
                },
                6 => switch (row_log) {
                    4 => searchRow(6, 4, ctx, ip_position),
                    5 => searchRow(6, 5, ctx, ip_position),
                    6 => searchRow(6, 6, ctx, ip_position),
                    else => unreachable,
                },
                else => unreachable,
            };
        },
        .tree => return switch (mls) {
            4 => searchTree(4, ctx, ip_position),
            5 => searchTree(5, ctx, ip_position),
            6 => searchTree(6, ctx, ip_position),
            else => unreachable,
        },
    }
}

/// `ZSTD_highbit32` (`bits.h:174`): the index of the highest set bit.
inline fn highBit(value: u32) u5 {
    assert(value != 0);
    return @intCast(31 - @clz(value));
}

/// `ZSTD_compressBlock_lazy_generic` (`zstd_lazy.c:1516-1780`) for a
/// no-dictionary frame, at `depth` 0 (greedy), 1 (lazy), or 2 (lazy2 and
/// btlazy2), over the chosen search method.
fn lazyGeneric(
    comptime method: Method,
    comptime depth: u2,
    ctx: *Ctx,
    block_start: usize,
    rep: *[3]u32,
    store: *Store,
) void {
    const source = ctx.source;
    const iend = ctx.iend;
    const row_margin: usize = if (method == .row) row_hash_cache_size else 0;
    const margin = hash_read_size + row_margin;
    const ilimit: usize = if (iend >= margin) iend - margin else 0;
    const prefix_lowest = ctx.prefixLowest();

    var ip = block_start;
    var anchor = block_start;
    const dict_and_prefix_length = block_start - prefix_lowest;
    if (dict_and_prefix_length == 0) ip += 1;

    var offset_1 = rep[0];
    var offset_2 = rep[1];
    var saved_1: u32 = 0;
    var saved_2: u32 = 0;
    {
        const first_v = Ctx.virt(ip);
        const max_rep = ctx.maxRep(first_v);
        if (offset_2 > max_rep) {
            saved_2 = offset_2;
            offset_2 = 0;
        }
        if (offset_1 > max_rep) {
            saved_1 = offset_1;
            offset_1 = 0;
        }
    }
    ctx.state.lazy_skipping = false;

    while (ip < ilimit) {
        var match_length: usize = 0;
        var off_base: u32 = 1; // REPCODE1_TO_OFFBASE
        var start: usize = ip + 1;

        // The repcode pre-check at ip + 1.
        if (offset_1 > 0 and read32(source, ip + 1 - offset_1) == read32(source, ip + 1)) {
            match_length = 4 + count(source, ip + 1 + 4, ip + 1 + 4 - offset_1, iend);
            if (depth == 0) {
                store.append(source, anchor, start, off_base, @intCast(match_length));
                anchor = start + match_length;
                ip = anchor;
                ctx.state.lazy_skipping = false;
                repChain(source, iend, ilimit, &ip, &anchor, &offset_1, &offset_2, store);
                continue;
            }
        }

        {
            const found = searchAt(method, ctx, ip);
            if (found.length > match_length) {
                match_length = found.length;
                start = ip;
                off_base = found.off_base;
            }
        }

        if (match_length < 4) {
            const step: usize = ((ip - anchor) >> search_strength) + 1;
            ip += step;
            ctx.state.lazy_skipping = step > lazy_skipping_step;
            continue;
        }

        if (depth >= 1) {
            while (ip < ilimit) {
                ip += 1;
                if (off_base != 0 and offset_1 > 0 and
                    read32(source, ip) == read32(source, ip - offset_1))
                {
                    const rep_ml = 4 + count(source, ip + 4, ip + 4 - offset_1, iend);
                    const gain2: i32 = @as(i32, @intCast(rep_ml)) * 3;
                    const gain1: i32 = @as(i32, @intCast(match_length)) * 3 -
                        @as(i32, highBit(off_base)) + 1;
                    if (rep_ml >= 4 and gain2 > gain1) {
                        match_length = rep_ml;
                        off_base = 1;
                        start = ip;
                    }
                }
                var better = false;
                {
                    const found = searchAt(method, ctx, ip);
                    if (found.length >= 4) {
                        const gain2: i32 = @as(i32, @intCast(found.length)) * 4 -
                            @as(i32, highBit(found.off_base));
                        const gain1: i32 = @as(i32, @intCast(match_length)) * 4 -
                            @as(i32, highBit(off_base)) + 4;
                        if (gain2 > gain1) {
                            match_length = found.length;
                            off_base = found.off_base;
                            start = ip;
                            better = true;
                        }
                    }
                }
                if (better) continue;
                if (depth == 2 and ip < ilimit) {
                    ip += 1;
                    if (off_base != 0 and offset_1 > 0 and
                        read32(source, ip) == read32(source, ip - offset_1))
                    {
                        const rep_ml = 4 + count(source, ip + 4, ip + 4 - offset_1, iend);
                        const gain2: i32 = @as(i32, @intCast(rep_ml)) * 4;
                        const gain1: i32 = @as(i32, @intCast(match_length)) * 4 -
                            @as(i32, highBit(off_base)) + 1;
                        if (rep_ml >= 4 and gain2 > gain1) {
                            match_length = rep_ml;
                            off_base = 1;
                            start = ip;
                        }
                    }
                    {
                        const found = searchAt(method, ctx, ip);
                        if (found.length >= 4) {
                            const gain2: i32 = @as(i32, @intCast(found.length)) * 4 -
                                @as(i32, highBit(found.off_base));
                            const gain1: i32 = @as(i32, @intCast(match_length)) * 4 -
                                @as(i32, highBit(off_base)) + 7;
                            if (gain2 > gain1) {
                                match_length = found.length;
                                off_base = found.off_base;
                                start = ip;
                                continue;
                            }
                        }
                    }
                }
                break;
            }
        }

        // Catch up: extend a real-offset match backward toward the anchor
        // and the block's prefix floor.
        if (off_base > 3) {
            const offset = off_base - 3;
            while (start > anchor and start - offset > prefix_lowest and
                source[start - 1] == source[start - offset - 1])
            {
                start -= 1;
                match_length += 1;
            }
            offset_2 = offset_1;
            offset_1 = offset;
        }

        // Store the sequence, then drain the immediate repcode chain.
        store.append(source, anchor, start, off_base, @intCast(match_length));
        anchor = start + match_length;
        ip = anchor;
        if (ctx.state.lazy_skipping) ctx.state.lazy_skipping = false;
        repChain(source, iend, ilimit, &ip, &anchor, &offset_1, &offset_2, store);
    }

    saved_2 = if (saved_1 != 0 and offset_1 != 0) saved_1 else saved_2;
    rep[0] = if (offset_1 != 0) offset_1 else saved_1;
    rep[1] = if (offset_2 != 0) offset_2 else saved_2;
    store.appendTrailing(source, anchor, iend);
}

/// The immediate repcode chain (`zstd_lazy.c:1731-1741`): while
/// Repeated_Offset2 matches at the new position, emit zero-literal repcode
/// sequences, swapping rep1/rep2 each time.
fn repChain(
    source: []const u8,
    iend: usize,
    ilimit: usize,
    ip: *usize,
    anchor: *usize,
    offset_1: *u32,
    offset_2: *u32,
    store: *Store,
) void {
    while (ip.* <= ilimit and offset_2.* > 0 and
        read32(source, ip.*) == read32(source, ip.* - offset_2.*))
    {
        const run_length = 4 + count(source, ip.* + 4, ip.* + 4 - offset_2.*, iend);
        const swap = offset_1.*;
        offset_1.* = offset_2.*;
        offset_2.* = swap;
        store.append(source, anchor.*, ip.*, 1, @intCast(run_length));
        ip.* += run_length;
        anchor.* = ip.*;
    }
}

/// Scan one block with the lazy family (`ZSTD_compressBlock_lazy_generic`,
/// `zstd_compress_literals`, etc.). `hash_table`, `chain_table`, and
/// `tag_table` are the frame's tables, sized by `block_compress.tableSizes`
/// for the strategy (row strategies use `hash_table` + `tag_table`; chain
/// and btlazy2 use `hash_table` + `chain_table`). `rep` carries the frame's
/// repeat offsets in and the block's final offsets out.
pub fn find(
    source: []const u8,
    block_start: usize,
    block_size: usize,
    params: Params,
    hash_table: []u32,
    chain_table: []u32,
    tag_table: []u8,
    state: *State,
    rep: *[3]u32,
    store: *Store,
) void {
    assert(block_size > 0);
    assert(block_start + block_size <= source.len);
    const window_size: u32 = @as(u32, 1) << @intCast(params.window_log);
    const low_frame: usize = if (block_start > window_size)
        block_start - window_size
    else
        0;
    const block_low_v: u32 = @intCast(low_frame + window_start_index);

    // The C's per-block `window_enforceMaxDist` clamp and the limited update
    // after a very long match (`zstd_compress.c:4631-4633, 3292-3300`).
    if (state.next_to_update < block_low_v) state.next_to_update = block_low_v;
    const block_v = Ctx.virt(block_start);
    if (block_v > state.next_to_update + 384) {
        const excess = block_v - state.next_to_update - 384;
        state.next_to_update = block_v - @min(192, excess);
    }

    const mls = params.lazyMls();
    const row_log = params.rowLog();
    var ctx: Ctx = .{
        .source = source,
        .iend = block_start + block_size,
        .params = params,
        .hash_table = hash_table,
        .chain_table = chain_table,
        .tag_table = tag_table,
        .state = state,
        .window_size = window_size,
        .block_low_v = block_low_v,
        .mls = mls,
        .row_log = row_log,
    };
    ctx.state.lazy_skipping = false;

    switch (params.strategy) {
        .greedy => if (params.usesRow())
            lazyGeneric(.row, 0, &ctx, block_start, rep, store)
        else
            lazyGeneric(.chain, 0, &ctx, block_start, rep, store),
        .lazy => if (params.usesRow())
            lazyGeneric(.row, 1, &ctx, block_start, rep, store)
        else
            lazyGeneric(.chain, 1, &ctx, block_start, rep, store),
        .lazy2 => if (params.usesRow())
            lazyGeneric(.row, 2, &ctx, block_start, rep, store)
        else
            lazyGeneric(.chain, 2, &ctx, block_start, rep, store),
        .btlazy2 => lazyGeneric(.tree, 2, &ctx, block_start, rep, store),
        else => unreachable,
    }
}
