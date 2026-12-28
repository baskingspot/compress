//! High-compression LZ4 block levels: lz4mid (level 2) and the hash-chain
//! levels 3-9, ported from lz4/lz4 v1.10.0 `lib/lz4hc.c` (BSD-2-Clause).
//! Independent-block output is byte-identical to liblz4 v1.10.0's
//! `LZ4_compress_HC(level)`. Linked history runs the same strategies over a
//! virtual `history ++ source` prefix view: valid frames that decode in every
//! reference, without promising liblz4's streaming continue-state bytes.
//!
//! Format: docs/specs/lz4-block-format.md, "Compressed block format".

const std = @import("std");
const assert = std.debug.assert;

const fastmem = @import("fastmem");

const common = @import("common.zig");
const readInt = common.readInt;
const writeInt = common.writeInt;

const minmatch = 4;
const mflimit_margin = 12;
const lastliterals = 5;
const ml_bits = 4;
const ml_mask: usize = (1 << ml_bits) - 1;
const run_mask: usize = 15;
const min_length = mflimit_margin + 1; // LZ4_minLength
const distance_max: u32 = 65535;
const opt_num: usize = 1 << 12;
const trailing_literals: usize = 3;

const hc_hash_log = 15;
const hc_hashtable_size = 1 << hc_hash_log;
const hc_dict_size = 1 << 16;
const mid_hash_log = hc_hash_log - 1;
const mid_hashtable_size = 1 << mid_hash_log;

const prefix_idx: u32 = 1 << 16;

/// One optimal-parser state: a sequence ending at a position, or a literal.
const OptEntry = struct {
    price: i32,
    off: i32,
    mlen: i32,
    litlen: i32,
};

/// The HC hash table (shared: lz4mid splits it into two 16-K-entry tables;
/// the hash chain and optimal parser use all 32 K entries), the 64-K-entry
/// delta chain, and the optimal parser's DP array.
pub const HcState = struct {
    hash_table: [hc_hashtable_size]u32,
    chain_table: [hc_dict_size]u16,
    next_to_update: u32,
    opt: [opt_num + trailing_literals]OptEntry,
};

const Match = struct {
    len: i32,
    off: i32,
    back: i32,
};

const no_match: Match = .{ .len = 0, .off = 0, .back = 0 };

const RepeatState = enum { untested, not, confirmed };

inline fn hashPtr(value: u32) usize {
    return @intCast((value *% 2654435761) >> (32 - hc_hash_log));
}

inline fn midHash4(value: u32) usize {
    return @intCast((value *% 2654435761) >> (32 - mid_hash_log));
}

inline fn midHash7(value: u64) usize {
    return @intCast(((value << 8) *% 58295818150454627) >> (64 - mid_hash_log));
}

inline fn midHash4Ptr(comptime View: type, view: View, position: usize) usize {
    return midHash4(view.load32(position));
}

inline fn midHash8Ptr(comptime View: type, view: View, position: usize) usize {
    return midHash7(view.load64(position));
}

/// Number of common bytes from the end of a 4-byte little-endian word:
/// `clz(val) >> 3` as liblz4's little-endian `LZ4HC_NbCommonBytes32`.
inline fn nbCommonBytes32(value: u32) u32 {
    return @as(u32, @clz(value)) >> 3;
}

/// Byte count of the common prefix of `a` and `b`, up to `limit` as an
/// absolute position in the view (liblz4's `LZ4_count`).
fn count(comptime View: type, view: View, a_start: usize, b_start: usize, limit: usize) usize {
    var offset: usize = 0;
    while (a_start + offset + 8 <= limit) : (offset += 8) {
        const diff = view.load64(a_start + offset) ^ view.load64(b_start + offset);
        if (diff != 0) return offset + (@as(usize, @ctz(diff)) >> 3);
    }
    while (a_start + offset < limit and
        view.byte(a_start + offset) == view.byte(b_start + offset))
    {
        offset += 1;
    }
    return offset;
}

/// Backward common-byte count (liblz4's `LZ4HC_countBack`), a negative or
/// zero byte offset relative to `ip`/`match`.
fn countBack(
    comptime View: type,
    view: View,
    ip: usize,
    match: usize,
    i_min: usize,
    m_min: usize,
) i32 {
    var back: i32 = 0;
    const min_i: i64 = @as(i64, @intCast(i_min)) - @as(i64, @intCast(ip));
    const min_m: i64 = @as(i64, @intCast(m_min)) - @as(i64, @intCast(match));
    const min = @max(min_i, min_m);
    assert(min <= 0);
    while (@as(i64, back) - min > 3) {
        const a_pos: usize = @intCast(@as(i64, @intCast(ip)) + back - 4);
        const b_pos: usize = @intCast(@as(i64, @intCast(match)) + back - 4);
        const diff = view.load32(a_pos) ^ view.load32(b_pos);
        if (diff != 0) {
            return back - @as(i32, @intCast(nbCommonBytes32(diff)));
        }
        back -= 4;
    }
    while (@as(i64, back) > min and
        view.byte(@intCast(@as(i64, @intCast(ip)) + back - 1)) ==
            view.byte(@intCast(@as(i64, @intCast(match)) + back - 1)))
    {
        back -= 1;
    }
    return back;
}

/// Count bytes from `ip` matching the repeating 4-byte `pattern32`,
/// little-endian bytes first, up to `i_end` (liblz4's `LZ4HC_countPattern`).
fn countPattern(
    comptime View: type,
    view: View,
    ip: usize,
    i_end: usize,
    pattern32: u32,
) usize {
    var at = ip;
    while (at < i_end) : (at += 1) {
        const phase: u5 = @intCast(((at - ip) & 3) * 8);
        const expected: u8 = @truncate(pattern32 >> phase);
        if (view.byte(at) != expected) break;
    }
    return at - ip;
}

/// Count bytes before `ip` matching the repeating pattern backward, down to
/// `i_low` (liblz4's `LZ4HC_reverseCountPattern`).
fn reverseCountPattern(
    comptime View: type,
    view: View,
    ip: usize,
    i_low: usize,
    pattern32: u32,
) usize {
    var at = ip;
    while (at >= i_low + 4) {
        if (view.load32(at - 4) != pattern32) break;
        at -= 4;
    }
    var phase: usize = 3;
    while (at > i_low) {
        const shift: u5 = @intCast(phase * 8);
        const expected: u8 = @truncate(pattern32 >> shift);
        if (view.byte(at - 1) != expected) break;
        at -= 1;
        if (phase > 0) phase -= 1;
    }
    return ip - at;
}

inline fn protectDictEnd(dict_limit: u32, match_index: u32) bool {
    return (dict_limit -% 1) -% match_index >= 3;
}

inline fn addSigned(base: usize, delta: i32) usize {
    const result: i64 = @as(i64, @intCast(base)) + delta;
    assert(result >= 0);
    return @intCast(result);
}

/// Insert all positions before `target_pos` into the hash/chain tables
/// (liblz4's `LZ4HC_Insert`).
fn insert(comptime View: type, view: View, state: *HcState, target_pos: usize) void {
    const target: u32 = @intCast(target_pos + prefix_idx);
    var index: u32 = state.next_to_update;
    while (index < target) : (index += 1) {
        const pos: usize = index - prefix_idx;
        const hash = hashPtr(view.load32(pos));
        var delta: u32 = index - state.hash_table[hash];
        if (delta > distance_max) delta = distance_max;
        state.chain_table[index & 0xffff] = @truncate(delta);
        state.hash_table[hash] = index;
    }
    state.next_to_update = target;
}

/// liblz4's `LZ4HC_InsertAndGetWiderMatch` for the prefix-only (no external
/// dictionary) form: inserts positions before `ip`, walks the chain up to
/// `max_attempts`, and returns the best match at least as long as `longest`.
fn insertAndGetWiderMatch(
    comptime View: type,
    view: View,
    state: *HcState,
    ip: usize,
    i_low_limit: usize,
    i_high_limit: usize,
    longest_in: i32,
    max_attempts: i32,
    pattern_analysis: bool,
    chain_swap: bool,
) Match {
    const ip_index: u32 = @intCast(ip + prefix_idx);
    const within_start_distance = prefix_idx + (distance_max + 1) > ip_index;
    const lowest_match_index: u32 = if (within_start_distance)
        prefix_idx
    else
        ip_index - distance_max;
    const look_back_length: i32 = @intCast(ip - i_low_limit);
    var nb_attempts: i32 = max_attempts;
    const pattern: u32 = view.load32(ip);
    var repeat: RepeatState = .untested;
    var src_pattern_length: usize = 0;
    var offset: i32 = 0;
    var s_back: i32 = 0;
    var longest: i32 = longest_in;
    var match_chain_pos: u32 = 0;

    insert(View, view, state, ip);
    var match_index: u32 = state.hash_table[hashPtr(pattern)];

    while (match_index >= lowest_match_index and nb_attempts > 0) {
        nb_attempts -= 1;
        var match_length: i32 = 0;
        const match_pos: usize = @intCast(match_index - prefix_idx);
        const low_end: usize = i_low_limit + @as(usize, @intCast(longest)) - 1;
        const match_end_signed: i64 = @as(i64, @intCast(match_pos)) - look_back_length +
            @as(i64, longest) - 1;
        assert(match_end_signed >= 0);
        const match_end: usize = @intCast(match_end_signed);
        if (view.load16(low_end) == view.load16(match_end)) {
            if (view.load32(match_pos) == pattern) {
                const back: i32 = if (look_back_length != 0)
                    countBack(View, view, ip, match_pos, i_low_limit, 0)
                else
                    0;
                const extra = count(
                    View,
                    view,
                    ip + minmatch,
                    match_pos + minmatch,
                    i_high_limit,
                );
                match_length = minmatch + @as(i32, @intCast(extra));
                match_length -= back;
                if (match_length > longest) {
                    longest = match_length;
                    offset = @intCast(ip_index - match_index);
                    s_back = back;
                }
            }
        }

        if (chain_swap and match_length == longest) {
            assert(look_back_length == 0);
            if (match_index + @as(u32, @intCast(longest)) <= ip_index) {
                const k_trigger = 4;
                var distance_to_next_match: u32 = 1;
                const end: i32 = longest - minmatch + 1;
                var step: i32 = 1;
                var accel: i32 = 1 << k_trigger;
                var pos: i32 = 0;
                while (pos < end) {
                    const index = (match_index + @as(u32, @intCast(pos))) & 0xffff;
                    const candidate_dist: u32 = state.chain_table[index];
                    step = accel >> k_trigger;
                    accel += 1;
                    if (candidate_dist > distance_to_next_match) {
                        distance_to_next_match = candidate_dist;
                        match_chain_pos = @intCast(pos);
                        accel = 1 << k_trigger;
                    }
                    pos += step;
                }
                if (distance_to_next_match > 1) {
                    if (distance_to_next_match > match_index) break;
                    match_index -= distance_to_next_match;
                    continue;
                }
            }
        }

        const dist_next_match: u16 = state.chain_table[match_index & 0xffff];
        if (pattern_analysis and dist_next_match == 1 and match_chain_pos == 0) {
            const match_candidate_idx: u32 = match_index - 1;
            if (repeat == .untested) {
                if (((pattern & 0xFFFF) == (pattern >> 16)) and
                    ((pattern & 0xFF) == (pattern >> 24)))
                {
                    repeat = .confirmed;
                    src_pattern_length = countPattern(
                        View,
                        view,
                        ip + 4,
                        i_high_limit,
                        pattern,
                    ) + 4;
                } else {
                    repeat = .not;
                }
            }
            if (repeat == .confirmed and match_candidate_idx >= lowest_match_index and
                protectDictEnd(prefix_idx, match_candidate_idx))
            {
                const candidate_pos: usize = @intCast(match_candidate_idx - prefix_idx);
                if (view.load32(candidate_pos) == pattern) {
                    const forward_len = countPattern(
                        View,
                        view,
                        candidate_pos + 4,
                        i_high_limit,
                        pattern,
                    ) + 4;
                    var back_len = reverseCountPattern(View, view, candidate_pos, 0, pattern);
                    const clamped_floor = @max(
                        match_candidate_idx - @as(u32, @intCast(back_len)),
                        lowest_match_index,
                    );
                    back_len = match_candidate_idx - clamped_floor;
                    const current_len = back_len + forward_len;
                    if (current_len >= src_pattern_length and
                        forward_len <= src_pattern_length)
                    {
                        const new_match_index =
                            match_candidate_idx + @as(u32, @intCast(forward_len)) -
                            @as(u32, @intCast(src_pattern_length));
                        match_index = if (protectDictEnd(prefix_idx, new_match_index))
                            new_match_index
                        else
                            prefix_idx;
                    } else {
                        const new_match_index = match_candidate_idx - @as(u32, @intCast(back_len));
                        if (!protectDictEnd(prefix_idx, new_match_index)) {
                            match_index = prefix_idx;
                        } else {
                            match_index = new_match_index;
                            if (look_back_length == 0) {
                                const max_ml = @min(current_len, src_pattern_length);
                                if (@as(usize, @intCast(longest)) < max_ml) {
                                    if (ip + prefix_idx - @as(usize, match_index) > distance_max) {
                                        break;
                                    }
                                    longest = @intCast(max_ml);
                                    offset = @intCast(ip_index - match_index);
                                }
                                const dist_to_next: u16 =
                                    state.chain_table[match_index & 0xffff];
                                if (dist_to_next > match_index) break;
                                match_index -= dist_to_next;
                            }
                        }
                    }
                    continue;
                }
            }
        }

        const follow = state.chain_table[(match_index + match_chain_pos) & 0xffff];
        match_index -= follow;
    }

    return .{ .len = longest, .off = offset, .back = s_back };
}

/// `LZ4HC_InsertAndFindBestMatch`: the wider match search at `ip` itself.
fn insertAndFindBestMatch(
    comptime View: type,
    view: View,
    state: *HcState,
    ip: usize,
    i_limit: usize,
    max_attempts: i32,
    pattern_analysis: bool,
) Match {
    return insertAndGetWiderMatch(
        View,
        view,
        state,
        ip,
        ip,
        i_limit,
        minmatch - 1,
        max_attempts,
        pattern_analysis,
        false,
    );
}

/// Write one literal-and-match sequence with liblz4's limited-output checks
/// (the exact `LZ4HC_encodeSequence` guards). Returns the new output offset.
fn encodeSequenceLimited(
    comptime View: type,
    view: View,
    target: []u8,
    op: usize,
    anchor: usize,
    ip: usize,
    match_len: usize,
    offset: usize,
    limited: bool,
) error{BufferTooSmall}!usize {
    assert(ip >= anchor);
    assert(offset > 0);
    assert(offset <= distance_max);
    assert(match_len >= minmatch);
    const literal_len = ip - anchor;
    const match_code = match_len - minmatch;
    const literal_ext: usize = if (literal_len >= run_mask)
        (literal_len - run_mask) / 255 + 1
    else
        0;
    const match_ext: usize = if (match_code >= ml_mask)
        (match_code - ml_mask) / 255 + 1
    else
        0;
    const exact_len = 1 + literal_ext + literal_len + 2 + match_ext;
    if (exact_len > target.len - op) return error.BufferTooSmall;
    if (limited and literal_len / 255 + literal_len + (2 + 1 + lastliterals) > target.len - op) {
        return error.BufferTooSmall;
    }

    var token: u8 = 0;
    if (literal_len >= run_mask) {
        token = @intCast(run_mask << ml_bits);
    } else {
        token = @intCast(literal_len << ml_bits);
    }
    var at = op + 1;
    if (literal_len >= run_mask) {
        var remaining = literal_len - run_mask;
        while (remaining >= 255) : (remaining -= 255) {
            target[at] = 255;
            at += 1;
        }
        target[at] = @intCast(remaining);
        at += 1;
    }
    const block_start = view.blockStart();
    const literals = view.sourceSlice()[anchor - block_start .. ip - block_start];
    fastmem.copy(u8, target[at..][0..literals.len], literals);
    at += literals.len;
    writeInt(u16, target[at..][0..2], @intCast(offset));
    at += 2;

    if (limited and match_code / 255 + (1 + lastliterals) > target.len - at) {
        return error.BufferTooSmall;
    }
    if (match_code >= ml_mask) {
        token += @intCast(ml_mask);
        var remaining = match_code - ml_mask;
        while (remaining >= 510) : (remaining -= 510) {
            target[at] = 255;
            target[at + 1] = 255;
            at += 2;
        }
        if (remaining >= 255) {
            target[at] = 255;
            at += 1;
            remaining -= 255;
        }
        target[at] = @intCast(remaining);
        at += 1;
    } else {
        token += @intCast(match_code);
    }
    target[op] = token;
    return at;
}

/// Write the final literal-only sequence with liblz4's limited-output check.
fn emitLastLiteralsHc(
    comptime View: type,
    view: View,
    target: []u8,
    op: usize,
    anchor: usize,
    i_end: usize,
) error{BufferTooSmall}!usize {
    const last_run = i_end - anchor;
    const ll_add = (last_run + 255 - run_mask) / 255;
    const total_size = 1 + ll_add + last_run;
    if (total_size > target.len - op) return error.BufferTooSmall;
    var at = op + 1;
    if (last_run >= run_mask) {
        var remaining = last_run - run_mask;
        while (remaining >= 255) : (remaining -= 255) {
            target[op] = @intCast(run_mask << ml_bits);
            target[at] = 255;
            at += 1;
        }
        target[op] = @intCast(run_mask << ml_bits);
        target[at] = @intCast(remaining);
        at += 1;
    } else {
        target[op] = @intCast(last_run << ml_bits);
    }
    const block_start = view.blockStart();
    const literals = view.sourceSlice()[anchor - block_start ..];
    fastmem.copy(u8, target[at..][0..literals.len], literals);
    at += literals.len;
    return at;
}

fn addPos8(comptime View: type, view: View, hash8: []u32, position: usize, index: u32) void {
    hash8[midHash8Ptr(View, view, position)] = index;
}

fn addPos4(comptime View: type, view: View, hash4: []u32, position: usize, index: u32) void {
    hash4[midHash4Ptr(View, view, position)] = index;
}

/// Level 2: liblz4's `LZ4MID_compress`. Independent-block output is byte-pinned
/// to `LZ4_compress_HC(2)`.
pub fn compressMid(
    comptime View: type,
    view: View,
    target: []u8,
    limited: bool,
    state: *HcState,
) error{BufferTooSmall}!usize {
    const block_start = view.blockStart();
    const input_size = view.sourceLen();
    const total = view.totalLen();
    var ip: usize = block_start;
    var anchor: usize = ip;
    var op: usize = 0;

    if (input_size < min_length) {
        return emitLastLiteralsHc(View, view, target, op, anchor, total);
    }

    fastmem.set(u32, &state.hash_table, 0);
    const hash4: []u32 = state.hash_table[0..mid_hashtable_size];
    const hash8: []u32 = state.hash_table[mid_hashtable_size..hc_hashtable_size];
    const history_len = view.historyLen();
    var seed: usize = 0;
    while (seed < history_len) : (seed += 1) {
        const index: u32 = @intCast(seed + prefix_idx);
        addPos8(View, view, hash8, seed, index);
        addPos4(View, view, hash4, seed, index);
    }

    const mflimit = total - mflimit_margin;
    const matchlimit = total - lastliterals;
    const ilimit = total - 8;
    const ilimit_idx: u32 = @intCast(ilimit + prefix_idx);

    while (ip <= mflimit) {
        const ip_index: u32 = @intCast(ip + prefix_idx);
        var match_length: usize = 0;
        var match_distance: usize = 0;
        var found = false;

        // Long-match table first.
        const h8 = midHash8Ptr(View, view, ip);
        const pos8 = hash8[h8];
        assert(h8 < mid_hashtable_size);
        assert(pos8 < ip_index);
        hash8[h8] = ip_index;
        if (ip_index - pos8 <= distance_max and pos8 >= prefix_idx) {
            const match_pos: usize = @intCast(pos8 - prefix_idx);
            match_length = count(View, view, ip, match_pos, matchlimit);
            if (match_length >= minmatch) {
                match_distance = ip_index - pos8;
                found = true;
            }
        }

        if (!found) {
            const h4 = midHash4Ptr(View, view, ip);
            const pos4 = hash4[h4];
            assert(h4 < mid_hashtable_size);
            assert(pos4 < ip_index);
            hash4[h4] = ip_index;
            if (ip_index - pos4 <= distance_max and pos4 >= prefix_idx) {
                const match_pos: usize = @intCast(pos4 - prefix_idx);
                match_length = count(View, view, ip, match_pos, matchlimit);
                if (match_length >= minmatch) {
                    const h8_next = midHash8Ptr(View, view, ip + 1);
                    const pos8_next = hash8[h8_next];
                    const m2_distance = ip_index + 1 - pos8_next;
                    match_distance = ip_index - pos4;
                    if (m2_distance <= distance_max and pos8_next >= prefix_idx and
                        ip < mflimit)
                    {
                        const m2_pos: usize = @intCast(pos8_next - prefix_idx);
                        const ml2 = count(View, view, ip + 1, m2_pos, matchlimit);
                        if (ml2 > match_length) {
                            hash8[h8_next] = ip_index + 1;
                            ip += 1;
                            match_length = ml2;
                            match_distance = m2_distance;
                        }
                    }
                    found = true;
                }
            }
        }

        if (!found) {
            ip += 1 + ((ip - anchor) >> 9);
            continue;
        }

        // Catch back over preceding literals (the loop index stays the
        // top-of-iteration one, as in liblz4).
        while (ip > anchor and ip > match_distance and
            view.byte(ip - 1) == view.byte(ip - match_distance - 1))
        {
            ip -= 1;
            match_length += 1;
        }

        addPos8(View, view, hash8, ip + 1, ip_index + 1);
        addPos8(View, view, hash8, ip + 2, ip_index + 2);
        addPos4(View, view, hash4, ip + 1, ip_index + 1);

        op = try encodeSequenceLimited(
            View,
            view,
            target,
            op,
            anchor,
            ip,
            match_length,
            match_distance,
            limited,
        );
        ip += match_length;
        anchor = ip;

        const end_match_idx: u32 = @intCast(ip + prefix_idx);
        const pos_m2 = end_match_idx - 2;
        if (pos_m2 < ilimit_idx) {
            if (ip > 5) addPos8(View, view, hash8, ip - 5, end_match_idx - 5);
            addPos8(View, view, hash8, ip - 3, end_match_idx - 3);
            addPos8(View, view, hash8, ip - 2, end_match_idx - 2);
            addPos4(View, view, hash4, ip - 2, end_match_idx - 2);
            addPos4(View, view, hash4, ip - 1, end_match_idx - 1);
        }
    }

    return emitLastLiteralsHc(View, view, target, op, anchor, total);
}

/// Levels 3-9: liblz4's `LZ4HC_compress_hashChain` with `max_attempts` searches
/// and pattern analysis enabled above 128 attempts (level 9). Independent-block
/// output is byte-pinned to `LZ4_compress_HC(level)`.
pub fn compressChain(
    comptime View: type,
    view: View,
    target: []u8,
    max_attempts: i32,
    pattern_analysis: bool,
    limited: bool,
    state: *HcState,
) error{BufferTooSmall}!usize {
    const block_start = view.blockStart();
    const input_size = view.sourceLen();
    const total = view.totalLen();
    var ip: usize = block_start;
    var anchor: usize = ip;
    var op: usize = 0;

    if (input_size < min_length) {
        return emitLastLiteralsHc(View, view, target, op, anchor, total);
    }

    fastmem.set(u32, &state.hash_table, 0);
    state.next_to_update = prefix_idx;
    insert(View, view, state, block_start);

    const mflimit = total - mflimit_margin;
    const matchlimit = total - lastliterals;
    var m0: Match = no_match;
    var m1: Match = no_match;
    var m2: Match = no_match;
    var m3: Match = no_match;
    var start0: usize = 0;
    var start2: usize = 0;
    var start3: usize = 0;

    main: while (ip <= mflimit) {
        m1 = insertAndFindBestMatch(
            View,
            view,
            state,
            ip,
            matchlimit,
            max_attempts,
            pattern_analysis,
        );
        if (m1.len < minmatch) {
            ip += 1;
            continue :main;
        }
        start0 = ip;
        m0 = m1;

        search2: while (true) {
            if (ip + @as(usize, @intCast(m1.len)) <= mflimit) {
                start2 = ip + @as(usize, @intCast(m1.len)) - 2;
                m2 = insertAndGetWiderMatch(
                    View,
                    view,
                    state,
                    start2,
                    ip,
                    matchlimit,
                    m1.len,
                    max_attempts,
                    pattern_analysis,
                    false,
                );
                start2 = addSigned(start2, m2.back);
            } else {
                m2 = no_match;
            }

            if (m2.len <= m1.len) {
                op = try encodeSequenceLimited(
                    View,
                    view,
                    target,
                    op,
                    anchor,
                    ip,
                    @intCast(m1.len),
                    @intCast(m1.off),
                    limited,
                );
                ip += @intCast(m1.len);
                anchor = ip;
                continue :main;
            }

            if (start0 < ip) {
                if (start2 < ip + @as(usize, @intCast(m0.len))) {
                    ip = start0;
                    m1 = m0;
                }
            }

            if (start2 - ip < 3) {
                ip = start2;
                m1 = m2;
                continue :search2;
            }

            search3: while (true) {
                if (start2 - ip < 18) { // OPTIMAL_ML = (ml_mask-1)+minmatch
                    var new_ml = m1.len;
                    if (new_ml > 18) new_ml = 18;
                    const end2 = start2 + @as(usize, @intCast(m2.len)) - minmatch;
                    if (ip + @as(usize, @intCast(new_ml)) > end2) {
                        new_ml = @intCast(end2 - ip);
                    }
                    const correction = new_ml - @as(i32, @intCast(start2 - ip));
                    if (correction > 0) {
                        start2 += @as(usize, @intCast(correction));
                        m2.len -= correction;
                    }
                }

                if (start2 + @as(usize, @intCast(m2.len)) <= mflimit) {
                    start3 = start2 + @as(usize, @intCast(m2.len)) - 3;
                    m3 = insertAndGetWiderMatch(
                        View,
                        view,
                        state,
                        start3,
                        start2,
                        matchlimit,
                        m2.len,
                        max_attempts,
                        pattern_analysis,
                        false,
                    );
                    start3 = addSigned(start3, m3.back);
                } else {
                    m3 = no_match;
                }

                if (m3.len <= m2.len) {
                    if (start2 < ip + @as(usize, @intCast(m1.len))) {
                        m1.len = @intCast(start2 - ip);
                    }
                    op = try encodeSequenceLimited(
                        View,
                        view,
                        target,
                        op,
                        anchor,
                        ip,
                        @intCast(m1.len),
                        @intCast(m1.off),
                        limited,
                    );
                    ip += @intCast(m1.len);
                    anchor = ip;
                    ip = start2;
                    op = try encodeSequenceLimited(
                        View,
                        view,
                        target,
                        op,
                        anchor,
                        ip,
                        @intCast(m2.len),
                        @intCast(m2.off),
                        limited,
                    );
                    ip += @intCast(m2.len);
                    anchor = ip;
                    continue :main;
                }

                if (start3 < ip + @as(usize, @intCast(m1.len)) + 3) {
                    if (start3 >= ip + @as(usize, @intCast(m1.len))) {
                        if (start2 < ip + @as(usize, @intCast(m1.len))) {
                            const correction: i32 =
                                @intCast(ip + @as(usize, @intCast(m1.len)) - start2);
                            start2 += @as(usize, @intCast(correction));
                            m2.len -= correction;
                            if (m2.len < minmatch) {
                                start2 = start3;
                                m2 = m3;
                            }
                        }
                        op = try encodeSequenceLimited(
                            View,
                            view,
                            target,
                            op,
                            anchor,
                            ip,
                            @intCast(m1.len),
                            @intCast(m1.off),
                            limited,
                        );
                        ip += @intCast(m1.len);
                        anchor = ip;
                        ip = start3;
                        m1 = m3;
                        start0 = start2;
                        m0 = m2;
                        continue :search2;
                    }
                    start2 = start3;
                    m2 = m3;
                    continue :search3;
                }

                // Three ascending matches: emit m1, rotate m2/m3 down.
                if (start2 < ip + @as(usize, @intCast(m1.len))) {
                    if (start2 - ip < 18) {
                        if (m1.len > 18) m1.len = 18;
                        const end2 = start2 + @as(usize, @intCast(m2.len)) - minmatch;
                        if (ip + @as(usize, @intCast(m1.len)) > end2) {
                            m1.len = @intCast(end2 - ip);
                        }
                        const correction = m1.len - @as(i32, @intCast(start2 - ip));
                        if (correction > 0) {
                            start2 += @as(usize, @intCast(correction));
                            m2.len -= correction;
                        }
                    } else {
                        m1.len = @intCast(start2 - ip);
                    }
                }
                op = try encodeSequenceLimited(
                    View,
                    view,
                    target,
                    op,
                    anchor,
                    ip,
                    @intCast(m1.len),
                    @intCast(m1.off),
                    limited,
                );
                ip += @intCast(m1.len);
                anchor = ip;
                ip = start2;
                m1 = m2;
                start2 = start3;
                m2 = m3;
                continue :search3;
            }
        }
    }

    return emitLastLiteralsHc(View, view, target, op, anchor, total);
}

inline fn literalsPrice(litlen: i32) i32 {
    assert(litlen >= 0);
    var price = litlen;
    if (litlen >= @as(i32, run_mask)) {
        price += 1 + @divTrunc(litlen - @as(i32, run_mask), 255);
    }
    return price;
}

inline fn sequencePrice(litlen: i32, matchlen: i32) i32 {
    assert(litlen >= 0);
    assert(matchlen >= minmatch);
    var price: i32 = 1 + 2;
    price += literalsPrice(litlen);
    if (matchlen >= @as(i32, ml_mask + minmatch)) {
        price += 1 + @divTrunc(matchlen - @as(i32, ml_mask + minmatch), 255);
    }
    return price;
}

/// liblz4's `LZ4HC_FindLongerMatch`: a wider-match search with pattern
/// analysis and chain swapping. Returns a zero match when nothing beats
/// `min_len`.
fn findLongerMatch(
    comptime View: type,
    view: View,
    state: *HcState,
    ip: usize,
    i_high_limit: usize,
    min_len: i32,
    nb_searches: i32,
) Match {
    const found = insertAndGetWiderMatch(
        View,
        view,
        state,
        ip,
        ip,
        i_high_limit,
        min_len,
        nb_searches,
        true,
        true,
    );
    assert(found.back == 0);
    if (found.len <= min_len) return no_match;
    return found;
}

fn optAt(state: *HcState, index: i32) *OptEntry {
    assert(index >= 0);
    return &state.opt[@intCast(index)];
}

inline fn optPrice(state: *HcState, index: i32) i32 {
    return optAt(state, index).price;
}

/// Levels 10-12: liblz4's `LZ4HC_compress_optimal`. Independent-block output
/// is byte-pinned to `LZ4_compress_HC(10..12)`.
pub fn compressOptimal(
    comptime View: type,
    view: View,
    target: []u8,
    nb_searches: i32,
    sufficient_len_in: usize,
    full_update: bool,
    limited: bool,
    state: *HcState,
) error{BufferTooSmall}!usize {
    const block_start = view.blockStart();
    const total = view.totalLen();
    var ip: usize = block_start;
    var anchor: usize = ip;
    var op: usize = 0;

    // The main loop needs mflimit_margin source bytes before a match can
    // start. With no history a 12-byte block has no earlier position to match
    // either. Skip the state clears: they dominate a literal-only block.
    const source_len = view.sourceLen();
    const cannot_match = source_len < mflimit_margin or
        (source_len < min_length and view.historyLen() == 0);
    if (cannot_match) {
        return emitLastLiteralsHc(View, view, target, op, anchor, total);
    }

    fastmem.set(u32, &state.hash_table, 0);
    state.next_to_update = prefix_idx;
    // The DP array is written before it is read; clearing keeps unwritten
    // slots deterministic in safe builds.
    fastmem.set(u32, @ptrCast(&state.opt), 0);

    var sufficient_len = sufficient_len_in;
    if (sufficient_len >= opt_num) sufficient_len = opt_num - 1;

    const mflimit = total - mflimit_margin;
    const matchlimit = total - lastliterals;
    while (ip <= mflimit) {
        op = try optimalStep(
            View,
            view,
            state,
            target,
            &ip,
            &anchor,
            op,
            mflimit,
            matchlimit,
            nb_searches,
            sufficient_len,
            full_update,
            limited,
        );
    }
    return emitLastLiteralsHc(View, view, target, op, anchor, total);
}

/// One outer iteration of the optimal parser: find a match at `ip`, build
/// the DP prices, backtrack, and encode the chosen sequences. Updates `ip`,
/// `anchor`, and returns the new output offset.
fn optimalStep(
    comptime View: type,
    view: View,
    state: *HcState,
    target: []u8,
    ip_ptr: *usize,
    anchor_ptr: *usize,
    op_in: usize,
    mflimit: usize,
    matchlimit: usize,
    nb_searches: i32,
    sufficient_len: usize,
    full_update: bool,
    limited: bool,
) error{BufferTooSmall}!usize {
    var ip = ip_ptr.*;
    var anchor = anchor_ptr.*;
    var op = op_in;
    const llen: i32 = @intCast(ip - anchor);

    const first_match = findLongerMatch(
        View,
        view,
        state,
        ip,
        matchlimit,
        minmatch - 1,
        nb_searches,
    );
    if (first_match.len == 0) {
        ip += 1;
        ip_ptr.* = ip;
        anchor_ptr.* = anchor;
        return op;
    }
    if (@as(usize, @intCast(first_match.len)) > sufficient_len) {
        const ml: usize = @intCast(first_match.len);
        op = try encodeSequenceLimited(
            View,
            view,
            target,
            op,
            anchor,
            ip,
            ml,
            @intCast(first_match.off),
            limited,
        );
        ip += ml;
        anchor = ip;
        ip_ptr.* = ip;
        anchor_ptr.* = anchor;
        return op;
    }

    // Initial literal prices for positions 0..MINMATCH-1.
    var r_pos: i32 = 0;
    while (r_pos < @as(i32, minmatch)) : (r_pos += 1) {
        optAt(state, r_pos).* = .{
            .price = literalsPrice(llen + r_pos),
            .off = 0,
            .mlen = 1,
            .litlen = llen + r_pos,
        };
    }
    // Initial match prices.
    var mlen: i32 = minmatch;
    while (mlen <= first_match.len) : (mlen += 1) {
        optAt(state, mlen).* = .{
            .price = sequencePrice(llen, mlen),
            .off = first_match.off,
            .mlen = mlen,
            .litlen = llen,
        };
    }
    var last_match_pos: i32 = first_match.len;
    var add_lit: i32 = 1;
    while (add_lit <= @as(i32, trailing_literals)) : (add_lit += 1) {
        optAt(state, last_match_pos + add_lit).* = .{
            .price = optPrice(state, last_match_pos) + literalsPrice(add_lit),
            .off = 0,
            .mlen = 1,
            .litlen = add_lit,
        };
    }

    var cur: i32 = 1;
    var encode_early = false;
    var best_mlen: i32 = 0;
    var best_off: i32 = 0;
    while (cur < last_match_pos) : (cur += 1) {
        const cur_ptr = ip + @as(usize, @intCast(cur));
        if (cur_ptr > mflimit) break;
        if (full_update) {
            if (optPrice(state, cur + 1) <= optPrice(state, cur) and
                optPrice(state, cur + @as(i32, minmatch)) < optPrice(state, cur) + 3)
            {
                continue;
            }
        } else {
            if (optPrice(state, cur + 1) <= optPrice(state, cur)) continue;
        }
        const min_len: i32 = if (full_update) minmatch - 1 else last_match_pos - cur;
        const new_match = findLongerMatch(
            View,
            view,
            state,
            cur_ptr,
            matchlimit,
            min_len,
            nb_searches,
        );
        if (new_match.len == 0) continue;
        if (@as(usize, @intCast(new_match.len)) > sufficient_len or
            new_match.len + cur >= @as(i32, opt_num))
        {
            best_mlen = new_match.len;
            best_off = new_match.off;
            last_match_pos = cur + 1;
            encode_early = true;
            break;
        }
        updateOptimalPrices(state, cur, new_match, &last_match_pos);
    }
    if (!encode_early) {
        best_mlen = optAt(state, last_match_pos).mlen;
        best_off = optAt(state, last_match_pos).off;
        cur = last_match_pos - best_mlen;
    }

    // Reverse traversal reconstructs the elected sequences in forward order.
    var candidate_pos = cur;
    var selected_mlen = best_mlen;
    var selected_off = best_off;
    while (true) {
        const next_mlen = optAt(state, candidate_pos).mlen;
        const next_off = optAt(state, candidate_pos).off;
        optAt(state, candidate_pos).mlen = selected_mlen;
        optAt(state, candidate_pos).off = selected_off;
        selected_mlen = next_mlen;
        selected_off = next_off;
        if (next_mlen > candidate_pos) break;
        assert(next_mlen > 0);
        candidate_pos -= next_mlen;
    }

    var rel: i32 = 0;
    while (rel < last_match_pos) {
        const ml = optAt(state, rel).mlen;
        const off = optAt(state, rel).off;
        if (ml == 1) {
            ip += 1;
            rel += 1;
            continue;
        }
        rel += ml;
        assert(ml >= minmatch);
        op = try encodeSequenceLimited(
            View,
            view,
            target,
            op,
            anchor,
            ip,
            @intCast(ml),
            @intCast(off),
            limited,
        );
        ip += @intCast(ml);
        anchor = ip;
    }
    ip_ptr.* = ip;
    anchor_ptr.* = anchor;
    return op;
}

/// The price-relaxation body of the optimal parser at `cur`: literal prices
/// before the match, every match length, and the trailing literal entries.
fn updateOptimalPrices(
    state: *HcState,
    cur: i32,
    new_match: Match,
    last_match_pos: *i32,
) void {
    const base_litlen = optAt(state, cur).litlen;
    var litlen: i32 = 1;
    while (litlen < @as(i32, minmatch)) : (litlen += 1) {
        const price = optPrice(state, cur) - literalsPrice(base_litlen) +
            literalsPrice(base_litlen + litlen);
        const pos = cur + litlen;
        if (price < optPrice(state, pos)) {
            optAt(state, pos).* = .{
                .price = price,
                .off = 0,
                .mlen = 1,
                .litlen = base_litlen + litlen,
            };
        }
    }
    const match_ml = new_match.len;
    var ml: i32 = minmatch;
    while (ml <= match_ml) : (ml += 1) {
        const pos = cur + ml;
        var price: i32 = 0;
        var ll: i32 = 0;
        if (optAt(state, cur).mlen == 1) {
            ll = optAt(state, cur).litlen;
            const prev: i32 = if (cur > ll) optPrice(state, cur - ll) else 0;
            price = prev + sequencePrice(ll, ml);
        } else {
            ll = 0;
            price = optPrice(state, cur) + sequencePrice(0, ml);
        }
        if (pos > last_match_pos.* + @as(i32, trailing_literals) or
            price <= optPrice(state, pos))
        {
            if (ml == match_ml and last_match_pos.* < pos) last_match_pos.* = pos;
            optAt(state, pos).* = .{
                .price = price,
                .off = new_match.off,
                .mlen = ml,
                .litlen = ll,
            };
        }
    }
    var add_lit: i32 = 1;
    while (add_lit <= @as(i32, trailing_literals)) : (add_lit += 1) {
        const pos = last_match_pos.* + add_lit;
        optAt(state, pos).* = .{
            .price = optPrice(state, last_match_pos.*) + literalsPrice(add_lit),
            .off = 0,
            .mlen = 1,
            .litlen = add_lit,
        };
    }
}
