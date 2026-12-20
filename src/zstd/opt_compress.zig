//! The zstd encoder's optimal parser — the C's `zstd_opt.c`
//! (`ZSTD_compressBlock_opt_generic` at `optLevel` 0, `ZSTD_compressBlock_opt0`
//! / `ZSTD_compressBlock_btopt`): the binary-tree match list, the 8-bit
//! fixed-point price model, and the HC3 table for `minMatch == 3`.
//!
//! Levels 11-19 run an optimal-parser class in some size class: `btopt`
//! (`optLevel` 0) in the <= 16-KiB class of levels 11-12, in the
//! <= 256-KiB / <= 128-KiB classes of levels 13-15, and in the default class
//! of levels 16-17; `btultra` (`optLevel` 2: fractional weights, no
//! long-offset handicap, extra literal lookahead) in the <= 16-KiB class of
//! levels 13-15, the <= 256-KiB / <= 128-KiB classes of levels 16-17, the
//! default class of level 18, and the <= 128-KiB class of level 18; and
//! `btultra2` (`optLevel` 2 plus the two-pass first block, `ZSTD_initStats_ultra`)
//! in level 18's <= 256-KiB / <= 16-KiB classes and every class of level 19.
//! The parser's no-dictionary path is the one wired in; a dictionary at
//! levels 4-19 is refused before a frame starts
//! (`encode.Error.DictionaryUnsupported`). The opt state (the two
//! 4099-entry match and price tables plus the four frequency tables) and the
//! HC3 table live in the caller's level-capacity buffer, like the C's
//! `optState_t` in the match-state workspace.
//!
//! The parser is a direct port of the C v1.5.7 arithmetic: every frequency
//! table, every price constant, the `ZSTD_downscaleStats` shift, the repcode
//! candidate loop, the `matchEndIdx - 8` insertion skip, and the tree's
//! left/right pointer updates are reproduced step for step so the emitted
//! sequences match the reference byte for byte.
//!
//! Format: docs/specs/rfc8878-zstd.txt §3.1.1.4 (offsets), §3.1.1.5
//! (the repeat offsets).
//! Lineage: facebook/zstd v1.5.7 `zstd_opt.c`; attribution in THIRD_PARTY.md.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const fastmem = @import("fastmem");

const match_compress = @import("match_compress.zig");
const count = match_compress.count;
const hashAt = match_compress.hashAt;
const Params = match_compress.Params;
const read32 = match_compress.read32;
const Store = match_compress.Store;
const Strategy = match_compress.Strategy;
const Sequence = @import("sequences_compress.zig").Sequence;

/// `ZSTD_OPT_NUM` (`zstd_internal.h:62`): the forward pass's window.
pub const opt_num: usize = 1 << 12;

/// `ZSTD_OPT_SIZE` (`zstd_compress_internal.h:226`): `ZSTD_OPT_NUM + 3`.
pub const opt_size: usize = opt_num + 3;

/// `MaxLL`, `MaxML`, `MaxOff`, `MaxLit` (`zstd_internal.h:102-106`).
pub const max_ll: usize = 35;
pub const max_ml: usize = 52;
pub const max_off: usize = 31;
pub const max_lit: usize = 255;

/// `BITCOST_MULTIPLIER` at `BITCOST_ACCURACY = 8`
/// (`zstd_opt.c:33-36`): the fixed-point scale of every price.
pub const bitcost_multiplier: u32 = 1 << 8;

/// `ZSTD_MAX_PRICE` (`zstd_opt.c:21`).
const max_price: i32 = 1 << 30;

/// `ZSTD_LITFREQ_ADD` (`zstd_opt.c:20`): the literal-frequency step.
const litfreq_add: u32 = 2;

/// `ZSTD_PREDEF_THRESHOLD` (`zstd_opt.c:23`).
const predef_threshold: usize = 8;

/// `ZSTD_WINDOW_START_INDEX` (`zstd_compress_internal.h:266`): fresh
/// positions start at 2, so 0 is "never written" in every table.
const window_start_index: u32 = 2;

/// `ZSTD_hash3`'s prime (`zstd_compress_internal.h:920`).
const prime3bytes: u32 = 506832829;

/// `ZSTD_HASHLOG3_MAX` (`zstd_compress.c:55-56`): the HC3 table's widest
/// live width, `min(17, windowLog)`. The buffered level capacity decides
/// how much of it a `Buffer` stores: 1 << 14 for levels 11-13 (their rows
/// reach minMatch 3 only in the <= 16-KiB class), 1 << 17 from level 14.
pub const hash3_entries_max: usize = 1 << 17;

/// `LL_bits` (`zstd_internal.h:119-124`): the literal-length code's extra
/// bits.
const ll_bits = [max_ll + 1]u8{
    0,  0,  0,  0,  0, 0,  0,  0,
    0,  0,  0,  0,  0, 0,  0,  0,
    1,  1,  1,  1,  2, 2,  3,  3,
    4,  6,  7,  8,  9, 10, 11, 12,
    13, 14, 15, 16,
};

/// `ML_bits` (`zstd_internal.h:136-142`): the match-length code's extra bits.
const ml_bits = [max_ml + 1]u8{
    0,  0,  0,  0,  0,  0, 0,  0,
    0,  0,  0,  0,  0,  0, 0,  0,
    0,  0,  0,  0,  0,  0, 0,  0,
    0,  0,  0,  0,  0,  0, 0,  0,
    1,  1,  1,  1,  2,  2, 3,  3,
    4,  4,  5,  7,  8,  9, 10, 11,
    12, 13, 14, 15, 16,
};

/// `LL_Code[64]` (`zstd_compress_internal.h:586-594`).
const ll_code_table = [64]u8{
    0,  1,  2,  3,  4,  5,  6,  7,
    8,  9,  10, 11, 12, 13, 14, 15,
    16, 16, 17, 17, 18, 18, 19, 19,
    20, 20, 20, 20, 21, 21, 21, 21,
    22, 22, 22, 22, 22, 22, 22, 22,
    23, 23, 23, 23, 23, 23, 23, 23,
    24, 24, 24, 24, 24, 24, 24, 24,
    24, 24, 24, 24, 24, 24, 24, 24,
};

/// `ML_Code[128]` (`zstd_compress_internal.h:603-611`).
const ml_code_table = [128]u8{
    0,  1,  2,  3,  4,  5,  6,  7,  8,  9,  10, 11, 12, 13, 14, 15,
    16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31,
    32, 32, 33, 33, 34, 34, 35, 35, 36, 36, 36, 36, 37, 37, 37, 37,
    38, 38, 38, 38, 38, 38, 38, 38, 39, 39, 39, 39, 39, 39, 39, 39,
    40, 40, 40, 40, 40, 40, 40, 40, 40, 40, 40, 40, 40, 40, 40, 40,
    41, 41, 41, 41, 41, 41, 41, 41, 41, 41, 41, 41, 41, 41, 41, 41,
    42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42,
    42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42, 42,
};

/// `ZSTD_optimal_t` (`zstd_compress_internal.h:216-222`).
pub const Optimal = struct {
    price: i32,
    off: u32,
    mlen: u32,
    litlen: u32,
    rep: [3]u32,
};

/// `ZSTD_match_t` (`zstd_compress_internal.h:194-197`).
pub const Match = struct {
    off: u32,
    len: u32,
};

/// `ZSTD_OptPrice_e` (`zstd_compress_internal.h:224`).
pub const PriceType = enum(u8) { dynamic = 0, predef = 1 };

/// `optState_t`'s tables (`zstd_compress_internal.h:227-247`) plus the
/// HC3 table and the match-state indices the parser advances (the C keeps
/// those in `ZSTD_MatchState_t`). Called `State` so the block layer can hold
/// one optional pointer in its cross-block state.
pub const State = struct {
    /// `opt.litFreq`, `opt.litLengthFreq`, `opt.matchLengthFreq`,
    /// `opt.offCodeFreq`.
    lit_freq: [max_lit + 1]u32,
    lit_length_freq: [max_ll + 1]u32,
    match_length_freq: [max_ml + 1]u32,
    off_code_freq: [max_off + 1]u32,
    /// `opt.matchTable` and `opt.priceTable`.
    match_table: [opt_size]Match,
    price_table: [opt_size]Optimal,
    /// `opt.litSum`, `opt.litLengthSum`, `opt.matchLengthSum`,
    /// `opt.offCodeSum` and the four base prices.
    lit_sum: u32,
    lit_length_sum: u32,
    match_length_sum: u32,
    off_code_sum: u32,
    lit_sum_base_price: u32,
    lit_length_sum_base_price: u32,
    match_length_sum_base_price: u32,
    off_code_sum_base_price: u32,
    price_type: PriceType,
    /// `ms->hashLog3`: the HC3 table's live width; 0 when unused. The table
    /// itself lives in the caller's level-capacity buffer.
    hash_log3: u6,
    /// `ms->nextToUpdate`, `ms->window.lowLimit`, `ms->window.dictLimit` in
    /// the slice's virtual indices (`position + 2 + base_shift`, where the
    /// per-frame shift lives in `block_compress.State.opt_base_shift` so the
    /// level-capacity buffer sizes stay unchanged).
    next_to_update: u32,
    low_limit_v: u32,
    dict_limit_v: u32,

    /// Rebase the state on a slice slide of `slide` bytes: the C's
    /// `ZSTD_reduceIndex` tail and `ZSTD_window_correctOverflow`
    /// (`zstd_compress.c:4526-4541`). `hash3_table` is the HC3 storage the
    /// buffer lent the parser; `base_shift` is the frame's persistent
    /// `btultra2` window-base offset.
    pub fn rebase(state: *State, hash3_table: []u32, slide: usize, base_shift: u32) void {
        const drop: u32 = @intCast(slide);
        const floor = window_start_index + base_shift;
        const threshold = drop + floor;
        if (state.hash_log3 > 0) {
            const live: usize = @as(usize, 1) << @intCast(state.hash_log3);
            assert(live <= hash3_table.len);
            for (hash3_table[0..live]) |*entry| {
                entry.* = if (entry.* < threshold) 0 else entry.* - drop;
            }
        }
        if (state.next_to_update < threshold) {
            state.next_to_update = floor;
        } else {
            state.next_to_update -= drop;
        }
        if (state.low_limit_v < threshold) {
            state.low_limit_v = floor;
        } else {
            state.low_limit_v -= drop;
        }
        if (state.dict_limit_v < threshold) {
            state.dict_limit_v = floor;
        } else {
            state.dict_limit_v -= drop;
        }
    }
};

/// Reset the per-frame statistics to the C's fresh-context state: no
/// frequencies collected (`lit_length_sum == 0` marks the first block), the
/// window at its start index, and the caller-supplied HC3 table zeroed.
pub fn init(state: *State, hash3_table: []u32) void {
    state.lit_freq = @splat(0);
    state.lit_length_freq = @splat(0);
    state.match_length_freq = @splat(0);
    state.off_code_freq = @splat(0);
    state.lit_sum = 0;
    state.lit_length_sum = 0;
    state.match_length_sum = 0;
    state.off_code_sum = 0;
    state.lit_sum_base_price = 0;
    state.lit_length_sum_base_price = 0;
    state.match_length_sum_base_price = 0;
    state.off_code_sum_base_price = 0;
    state.price_type = .dynamic;
    state.hash_log3 = 0;
    state.next_to_update = window_start_index;
    state.low_limit_v = window_start_index;
    state.dict_limit_v = window_start_index;
    fastmem.set(u32, hash3_table, 0);
}

/// `ZSTD_highbit32` (`bits.h:174`): the index of the highest set bit.
inline fn highBit(value: u32) u5 {
    assert(value != 0);
    return @intCast(31 - @clz(value));
}

/// `ZSTD_bitWeight` (`zstd_opt.c:43-46`): full-bit weight at the 8-bit price
/// scale.
inline fn bitWeight(stat: u32) u32 {
    return @as(u32, highBit(stat +% 1)) * bitcost_multiplier;
}

/// `ZSTD_fracWeight` (`zstd_opt.c:51-62`): the fractional-bit weight at the
/// 8-bit price scale, used by the `btultra` parser (`optLevel != 0`).
inline fn fracWeight(raw_stat: u32) u32 {
    const stat = raw_stat +% 1;
    assert(stat != 0);
    const hb: u5 = highBit(stat);
    assert(@as(u32, hb) + 8 < 31);
    const base_weight: u32 = @as(u32, hb) * bitcost_multiplier;
    const frac_weight: u32 = (stat << 8) >> hb;
    return base_weight + frac_weight;
}

/// `WEIGHT(stat, opt)` (`zstd_opt.c:31`): full-bit weights at `optLevel` 0
/// (`btopt`), fractional weights from 1 on (`btultra`).
inline fn weight(stat: u32, opt_level: u2) u32 {
    return if (opt_level != 0) fracWeight(stat) else bitWeight(stat);
}

/// `ZSTD_LLcode` (`zstd_compress_internal.h:584-596`).
inline fn llCode(lit_length: u32) u32 {
    if (lit_length > 63) return @as(u32, highBit(lit_length)) + 19;
    return ll_code_table[@intCast(lit_length)];
}

/// `ZSTD_MLcode` (`zstd_compress_internal.h:601-613`).
inline fn mlCode(ml_base: u32) u32 {
    if (ml_base > 127) return @as(u32, highBit(ml_base)) + 36;
    return ml_code_table[@intCast(ml_base)];
}

fn sumU32(table: []const u32) u32 {
    var total: u32 = 0;
    for (table) |value| total +%= value;
    return total;
}

/// `ZSTD_downscaleStats` (`zstd_opt.c:91-102`): halve every count by
/// `shift`, keeping at least `base` (0 or 1).
fn downscaleStats(table: []u32, shift: u5, base1: bool) u32 {
    var sum: u32 = 0;
    for (table) |*entry| {
        const base: u32 = if (base1) 1 else @intFromBool(entry.* > 0);
        const next = base + (entry.* >> shift);
        entry.* = next;
        sum +%= next;
    }
    return sum;
}

/// `ZSTD_scaleStats` (`zstd_opt.c:107-116`): downscale when the sum exceeds
/// `1 << log_target`.
fn scaleStats(table: []u32, log_target: u6) u32 {
    const previous = sumU32(table);
    const factor = previous >> @intCast(log_target);
    if (factor <= 1) return previous;
    return downscaleStats(table, highBit(factor), true);
}

/// `ZSTD_setBasePrices` (`zstd_opt.c:82-89`).
fn setBasePrices(state: *State, opt_level: u2) void {
    state.lit_sum_base_price = weight(state.lit_sum, opt_level);
    state.lit_length_sum_base_price = weight(state.lit_length_sum, opt_level);
    state.match_length_sum_base_price = weight(state.match_length_sum, opt_level);
    state.off_code_sum_base_price = weight(state.off_code_sum, opt_level);
}

/// `ZSTD_rescaleFreqs` (`zstd_opt.c:125-232`) for the no-dictionary path:
/// the first block seeds literals from the block's histogram and sequence
/// symbols from the C's base tables (or `price_type = predef` for a source of
/// at most 8 bytes); later blocks downscale the accumulated statistics.
fn rescaleFreqs(state: *State, source: []const u8, src_size: usize, opt_level: u2) void {
    state.price_type = .dynamic;
    if (state.lit_length_sum == 0) {
        if (src_size <= predef_threshold) state.price_type = .predef;
        state.lit_freq = @splat(0);
        for (source[0..src_size]) |byte| state.lit_freq[byte] += 1;
        state.lit_sum = downscaleStats(&state.lit_freq, 8, false);
        const base_ll = [max_ll + 1]u32{
            4, 2, 1, 1, 1, 1, 1, 1,
            1, 1, 1, 1, 1, 1, 1, 1,
            1, 1, 1, 1, 1, 1, 1, 1,
            1, 1, 1, 1, 1, 1, 1, 1,
            1, 1, 1, 1,
        };
        state.lit_length_freq = base_ll;
        state.lit_length_sum = sumU32(&state.lit_length_freq);
        state.match_length_freq = @splat(1);
        state.match_length_sum = (max_ml + 1);
        const base_of = [max_off + 1]u32{
            6, 2, 1, 1, 2, 3, 4, 4,
            4, 3, 2, 1, 1, 1, 1, 1,
            1, 1, 1, 1, 1, 1, 1, 1,
            1, 1, 1, 1, 1, 1, 1, 1,
        };
        state.off_code_freq = base_of;
        state.off_code_sum = sumU32(&state.off_code_freq);
    } else {
        state.lit_sum = scaleStats(&state.lit_freq, 12);
        state.lit_length_sum = scaleStats(&state.lit_length_freq, 11);
        state.match_length_sum = scaleStats(&state.match_length_freq, 11);
        state.off_code_sum = scaleStats(&state.off_code_freq, 11);
    }
    setBasePrices(state, opt_level);
}

/// `ZSTD_rawLiteralsCost` (`zstd_opt.c:267-292`).
fn rawLiteralsCost(
    state: *const State,
    source: []const u8,
    start: usize,
    lit_length: u32,
    opt_level: u2,
) u32 {
    if (lit_length == 0) return 0;
    if (state.price_type == .predef) {
        return (lit_length * 6) * bitcost_multiplier;
    }
    var price: u32 = state.lit_sum_base_price *% lit_length;
    const lit_price_max = state.lit_sum_base_price -% bitcost_multiplier;
    assert(state.lit_sum_base_price >= bitcost_multiplier);
    for (source[start..][0..lit_length]) |literal| {
        var lit_price = weight(state.lit_freq[literal], opt_level);
        if (lit_price > lit_price_max) lit_price = lit_price_max;
        price -%= lit_price;
    }
    return price;
}

/// `ZSTD_litLengthPrice` (`zstd_opt.c:295-316`).
fn litLengthPrice(state: *const State, lit_length: u32, opt_level: u2) u32 {
    if (state.price_type == .predef) return weight(lit_length, opt_level);
    if (lit_length == 128 * 1024) {
        return bitcost_multiplier + litLengthPrice(state, 128 * 1024 - 1, opt_level);
    }
    const code = llCode(lit_length);
    return @as(u32, ll_bits[code]) * bitcost_multiplier +
        (state.lit_length_sum_base_price -% weight(state.lit_length_freq[code], opt_level));
}

/// `ZSTD_getMatchPrice` (`zstd_opt.c:321-350`): the match's offset and
/// match-length price; `optLevel < 2` adds the long-offset handicap for
/// decompression speed, which `btultra` drops.
fn getMatchPrice(state: *const State, off_base: u32, match_length: u32, opt_level: u2) u32 {
    assert(match_length >= 3);
    const off_code: u32 = highBit(off_base);
    const ml_base = match_length - 3;
    if (state.price_type == .predef) {
        return weight(ml_base, opt_level) + (16 + off_code) * bitcost_multiplier;
    }
    var price: u32 = off_code * bitcost_multiplier +
        (state.off_code_sum_base_price -% weight(state.off_code_freq[off_code], opt_level));
    if (opt_level < 2 and off_code >= 20) {
        price +%= (off_code - 19) * 2 * bitcost_multiplier;
    }
    const code = mlCode(ml_base);
    price +%= @as(u32, ml_bits[code]) * bitcost_multiplier +
        (state.match_length_sum_base_price -% weight(state.match_length_freq[code], opt_level));
    price +%= bitcost_multiplier / 5;
    return price;
}

/// `ZSTD_updateStats` (`zstd_opt.c:341-372`): fold one emitted sequence into
/// the statistics.
fn updateStats(
    state: *State,
    lit_length: u32,
    source: []const u8,
    lit_start: usize,
    off_base: u32,
    match_length: u32,
) void {
    for (source[lit_start..][0..lit_length]) |literal| {
        state.lit_freq[literal] +%= litfreq_add;
    }
    state.lit_sum +%= lit_length * litfreq_add;
    const ll_code = llCode(lit_length);
    state.lit_length_freq[ll_code] +%= 1;
    state.lit_length_sum +%= 1;
    const off_code: u32 = highBit(off_base);
    state.off_code_freq[off_code] +%= 1;
    state.off_code_sum +%= 1;
    const ml_code = mlCode(match_length - 3);
    state.match_length_freq[ml_code] +%= 1;
    state.match_length_sum +%= 1;
}

/// `ZSTD_updateRep` (`zstd_compress_internal.h:818-835`): `off_base` in the
/// sequence store's numbering (1-3 repcodes, 4+ offset+3).
fn updateRep(rep: *[3]u32, off_base: u32, ll0: bool) void {
    if (off_base > 3) {
        rep[2] = rep[1];
        rep[1] = rep[0];
        rep[0] = off_base - 3;
    } else {
        const rep_code = off_base - 1 + @as(u32, @intFromBool(ll0));
        if (rep_code > 0) {
            const current_offset = if (rep_code == 3) rep[0] -% 1 else rep[rep_code];
            rep[2] = if (rep_code >= 2) rep[1] else rep[2];
            rep[1] = rep[0];
            rep[0] = current_offset;
        }
    }
}

/// `ZSTD_newRep` (`zstd_compress_internal.h:842-848`).
fn newRep(rep: [3]u32, off_base: u32, ll0: bool) [3]u32 {
    var next = rep;
    updateRep(&next, off_base, ll0);
    return next;
}

/// `ZSTD_hash3Ptr` (`zstd_compress_internal.h:921`).
inline fn hash3At(source: []const u8, position: usize, hash_log: u6) usize {
    assert(position + 4 <= source.len);
    const value: u32 = read32(source, position);
    const mixed: u32 = (value << 8) *% prime3bytes;
    return @intCast(mixed >> @intCast(32 - @as(u7, hash_log)));
}

/// `ZSTD_hashPtr`'s width dispatch for the optimal parser: `mls == 3` falls
/// to the C switch's `default:` case, the 4-byte hash.
inline fn hashAtMls(comptime mls: u3, source: []const u8, position: usize, hash_log: u6) usize {
    return hashAt(source, position, hash_log, if (mls == 3) 4 else mls);
}

/// One block's optimal-parser context: the slice and its window, the tables,
/// the frame state, and the parameter-derived constants.
const Ctx = struct {
    source: []const u8,
    iend: usize,
    params: Params,
    hash_table: []u32,
    chain_table: []u32,
    /// The caller's HC3 table (`minMatch == 3` only): 1 << 14 entries for
    /// the <= 16-KiB class, 1 << 17 for the wider rows.
    hash3_table: []u32,
    state: *State,
    window_size: u32,
    mls: u3,
    /// The C's `optLevel`: 0 for `btopt`, 2 for `btultra` and `btultra2`.
    opt_level: u2,
    sufficient_len: u32,
    bt_log: u5,
    bt_mask: u32,
    /// The C's `window.base -= srcSize` shift of `ZSTD_initStats_ultra`: the
    /// virtual index of slice position `p` is `p + window_start_index +
    /// base_shift`. Zero except during `btultra2`'s second first-block pass.
    base_shift: u32,

    /// `ZSTD_getLowestMatchIndex` (`zstd_compress_internal.h:1393-1406`) with
    /// no dictionary loaded.
    inline fn windowLow(ctx: *const Ctx, curr_v: u32) u32 {
        const within = curr_v -% ctx.state.low_limit_v;
        if (within > ctx.window_size) return curr_v -% ctx.window_size;
        return ctx.state.low_limit_v;
    }
};

/// `ZSTD_insertBt1` (`zstd_opt.c:432-548`): insert one position into the
/// binary tree, returning how far the tree update may skip ahead.
fn insertBt1(
    comptime mls: u3,
    ctx: *Ctx,
    idx_v: u32,
    iend: usize,
    window_low: u32,
) u32 {
    const source = ctx.source;
    const hash_log = ctx.params.hash_log;
    assert(idx_v >= window_start_index + ctx.base_shift);
    const idx_pos = idx_v - window_start_index - ctx.base_shift;
    const h = hashAtMls(mls, source, idx_pos, hash_log);
    var match_index = ctx.hash_table[h];
    const curr = idx_v;
    const bt_mask = ctx.bt_mask;
    const bt_low: u32 = if (bt_mask >= curr) 0 else curr - bt_mask;
    const curr_node: usize = 2 * @as(usize, @intCast(curr & bt_mask));
    var smaller_ptr: *u32 = &ctx.chain_table[curr_node];
    var larger_ptr: *u32 = &ctx.chain_table[curr_node + 1];
    var dummy: u32 = 0;
    var common_smaller: usize = 0;
    var common_larger: usize = 0;
    var match_end_idx: u32 = curr + 8 + 1;
    var best_length: usize = 8;
    var nb_compares: u32 = @as(u32, 1) << @intCast(ctx.params.search_log);
    ctx.hash_table[h] = curr;
    assert(window_low > 0);
    while (nb_compares > 0 and match_index >= window_low) : (nb_compares -= 1) {
        const next_node: usize = 2 * @as(usize, @intCast(match_index & bt_mask));
        var match_length = @min(common_smaller, common_larger);
        assert(match_index >= window_start_index + ctx.base_shift);
        const match_pos = match_index - window_start_index - ctx.base_shift;
        match_length += count(source, idx_pos + match_length, match_pos + match_length, iend);
        if (match_length > best_length) {
            best_length = match_length;
            if (match_length > match_end_idx - match_index) {
                match_end_idx = match_index + @as(u32, @intCast(match_length));
            }
        }
        if (idx_pos + match_length == iend) break;
        if (source[match_pos + match_length] < source[idx_pos + match_length]) {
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
    const positions: u32 = if (best_length > 384)
        @intCast(@min(192, best_length - 384))
    else
        0;
    assert(match_end_idx > curr + 8);
    return @max(positions, match_end_idx - (curr + 8));
}

/// `ZSTD_updateTree_internal` (`zstd_opt.c:562-580`): catch the tree up to
/// `target_v` (the current search position), with the C's skip step.
fn updateTreeInternal(
    comptime mls: u3,
    ctx: *Ctx,
    target_v: u32,
    iend: usize,
    window_low: u32,
) void {
    var idx = ctx.state.next_to_update;
    while (idx < target_v) {
        const forward = insertBt1(mls, ctx, idx, iend, window_low);
        assert(forward > 0);
        idx += forward;
    }
    ctx.state.next_to_update = target_v;
}

/// `ZSTD_insertAndFindFirstIndexHash3` (`zstd_opt.c:383-401`): catch the HC3
/// table up to `ip_pos` (exclusive) and return its candidate.
fn insertAndFindFirstIndexHash3(
    ctx: *Ctx,
    next_to_update3: *u32,
    ip_pos: usize,
) u32 {
    const hash_log3 = ctx.state.hash_log3;
    assert(hash_log3 > 0);
    assert(@as(usize, 1) << @intCast(hash_log3) <= ctx.hash3_table.len);
    var idx = next_to_update3.*;
    const target: u32 = @intCast(ip_pos + window_start_index + ctx.base_shift);
    const hash = hash3At(ctx.source, ip_pos, hash_log3);
    while (idx < target) : (idx += 1) {
        assert(idx >= window_start_index + ctx.base_shift);
        const pos = idx - window_start_index - ctx.base_shift;
        ctx.hash3_table[hash3At(ctx.source, pos, hash_log3)] = idx;
    }
    next_to_update3.* = target;
    return ctx.hash3_table[hash];
}

fn btGetAllMatchesInner(
    comptime mls: u3,
    ctx: *Ctx,
    matches: []Match,
    next_to_update3: *u32,
    ip_pos: usize,
    iend: usize,
    rep: *const [3]u32,
    ll0: bool,
    length_to_beat: u32,
) u32 {
    const source = ctx.source;
    const curr: u32 = @intCast(ip_pos + window_start_index + ctx.base_shift);
    const window_low = ctx.windowLow(curr);
    const match_low: u32 = if (window_low != 0) window_low else 1;
    const min_match: u32 = if (mls == 3) 3 else 4;
    var best_length: usize = length_to_beat - 1;
    var mnum: u32 = 0;
    const dict_limit = ctx.state.dict_limit_v;

    // Repcode check (`zstd_opt.c:650-687`): `ll0` skips rep1 for a
    // zero-literal sequence, and `repCode == 3` is the ll0 shift (rep1 - 1).
    {
        const last_rep: u32 = 3 + @as(u32, @intFromBool(ll0));
        var rep_code: u32 = @intFromBool(ll0);
        while (rep_code < last_rep) : (rep_code += 1) {
            const rep_offset: u32 = if (rep_code == 3) rep[0] -% 1 else rep[rep_code];
            const rep_index = curr -% rep_offset;
            var rep_len: usize = 0;
            if (rep_offset -% 1 < curr -% dict_limit) {
                if (rep_index >= window_low) {
                    const probe = ip_pos - rep_offset;
                    const equal_here = readMinMatch(source, ip_pos, min_match);
                    const equal_there = readMinMatch(source, probe, min_match);
                    if (equal_here == equal_there) {
                        rep_len = @as(usize, min_match) +
                            count(source, ip_pos + min_match, probe + min_match, iend);
                    }
                }
            }
            if (rep_len > best_length) {
                best_length = rep_len;
                matches[@intCast(mnum)] = .{
                    .off = rep_code - @as(u32, @intFromBool(ll0)) + 1,
                    .len = @intCast(rep_len),
                };
                mnum += 1;
                if (rep_len > ctx.sufficient_len or ip_pos + rep_len == iend) {
                    return mnum;
                }
            }
        }
    }

    // HC3 match finder (`zstd_opt.c:690-720`): `minMatch == 3` only, and
    // only while no repcode candidate reached 3 bytes.
    if (mls == 3 and best_length < 3) {
        const match_index3 = insertAndFindFirstIndexHash3(ctx, next_to_update3, ip_pos);
        if (match_index3 >= match_low and curr -% match_index3 < (1 << 18)) {
            assert(match_index3 >= window_start_index + ctx.base_shift);
            const match_pos = match_index3 - window_start_index - ctx.base_shift;
            const mlen = count(source, ip_pos, match_pos, iend);
            if (mlen >= 3) {
                best_length = mlen;
                matches[0] = .{
                    .off = curr - match_index3 + 3,
                    .len = @intCast(mlen),
                };
                mnum = 1;
                if (mlen > ctx.sufficient_len or ip_pos + mlen == iend) {
                    ctx.state.next_to_update = curr + 1;
                    return 1;
                }
            }
        }
    }

    const hash_log = ctx.params.hash_log;
    const h = hashAtMls(mls, source, ip_pos, hash_log);
    var match_index = ctx.hash_table[h];
    ctx.hash_table[h] = curr;
    var common_smaller: usize = 0;
    var common_larger: usize = 0;
    const bt_mask = ctx.bt_mask;
    const bt_low: u32 = if (bt_mask >= curr) 0 else curr - bt_mask;
    const curr_node: usize = 2 * @as(usize, @intCast(curr & bt_mask));
    var smaller_ptr: *u32 = &ctx.chain_table[curr_node];
    var larger_ptr: *u32 = &ctx.chain_table[curr_node + 1];
    var dummy: u32 = 0;
    var match_end_idx: u32 = curr + 8 + 1;
    var nb_compares: u32 = @as(u32, 1) << @intCast(ctx.params.search_log);
    while (nb_compares > 0 and match_index >= match_low) : (nb_compares -= 1) {
        const next_node: usize = 2 * @as(usize, @intCast(match_index & bt_mask));
        var match_length = @min(common_smaller, common_larger);
        assert(match_index >= window_start_index + ctx.base_shift);
        const match_pos = match_index - window_start_index - ctx.base_shift;
        match_length += count(source, ip_pos + match_length, match_pos + match_length, iend);
        if (match_length > best_length) {
            if (match_length > match_end_idx - match_index) {
                match_end_idx = match_index + @as(u32, @intCast(match_length));
            }
            best_length = match_length;
            matches[@intCast(mnum)] = .{
                .off = curr - match_index + 3,
                .len = @intCast(match_length),
            };
            mnum += 1;
            if (match_length > opt_num or ip_pos + match_length == iend) break;
        }
        assert(ip_pos + match_length < iend);
        if (source[match_pos + match_length] < source[ip_pos + match_length]) {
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
    assert(match_end_idx > curr + 8);
    ctx.state.next_to_update = match_end_idx - 8;
    return mnum;
}

/// `ZSTD_readMINMATCH` (`zstd_opt.c:375-385`) for the widths the optimal
/// parser uses (3 or 4).
inline fn readMinMatch(source: []const u8, position: usize, min_match: u32) u32 {
    if (min_match == 4) return read32(source, position);
    assert(position + 4 <= source.len);
    return read32(source, position) << 8;
}

/// `ZSTD_btGetAllMatches_internal` (`zstd_opt.c:815-838`): the skip check,
/// the tree update, and the match-list search.
fn btGetAllMatches(
    comptime mls: u3,
    ctx: *Ctx,
    matches: []Match,
    next_to_update3: *u32,
    ip_pos: usize,
    iend: usize,
    rep: *const [3]u32,
    ll0: bool,
    length_to_beat: u32,
) u32 {
    const curr_v: u32 = @intCast(ip_pos + window_start_index + ctx.base_shift);
    if (curr_v < ctx.state.next_to_update) return 0;
    const window_low = ctx.windowLow(curr_v);
    updateTreeInternal(mls, ctx, curr_v, iend, window_low);
    return btGetAllMatchesInner(
        mls,
        ctx,
        matches,
        next_to_update3,
        ip_pos,
        iend,
        rep,
        ll0,
        length_to_beat,
    );
}

/// Dispatch `btGetAllMatches` on the frame's `mls` (3-6).
fn getAllMatches(
    ctx: *Ctx,
    matches: []Match,
    next_to_update3: *u32,
    ip_pos: usize,
    iend: usize,
    rep: *const [3]u32,
    ll0: bool,
    length_to_beat: u32,
) u32 {
    return switch (ctx.mls) {
        3 => btGetAllMatches(
            3,
            ctx,
            matches,
            next_to_update3,
            ip_pos,
            iend,
            rep,
            ll0,
            length_to_beat,
        ),
        4 => btGetAllMatches(
            4,
            ctx,
            matches,
            next_to_update3,
            ip_pos,
            iend,
            rep,
            ll0,
            length_to_beat,
        ),
        5 => btGetAllMatches(
            5,
            ctx,
            matches,
            next_to_update3,
            ip_pos,
            iend,
            rep,
            ll0,
            length_to_beat,
        ),
        6 => btGetAllMatches(
            6,
            ctx,
            matches,
            next_to_update3,
            ip_pos,
            iend,
            rep,
            ll0,
            length_to_beat,
        ),
        else => unreachable,
    };
}

/// `LL_PRICE(l) - LL_PRICE(l - 1)` (`zstd_opt.c:1072`).
fn llIncPrice(state: *const State, lit_length: u32, opt_level: u2) i32 {
    return @as(i32, @intCast(litLengthPrice(state, lit_length, opt_level))) -
        @as(i32, @intCast(litLengthPrice(state, lit_length - 1, opt_level)));
}

/// The literal-relaxation step at `cur` (`zstd_opt.c:1212-1256`). From
/// `optLevel` 1 on, a literal replacing a match checks the next position
/// once more (`btultra`'s extra literal lookahead).
fn relaxLiteral(
    ctx: *Ctx,
    opt: []Optimal,
    cur: u32,
    ip_pos: usize,
    last_pos: *u32,
) void {
    const litlen = opt[cur - 1].litlen + 1;
    const literal_price: i32 = @intCast(rawLiteralsCost(
        ctx.state,
        ctx.source,
        ip_pos + cur - 1,
        1,
        ctx.opt_level,
    ));
    const ll_price: i32 = @intCast(litLengthPrice(ctx.state, litlen, ctx.opt_level));
    const ll_prev: i32 = @intCast(litLengthPrice(ctx.state, litlen - 1, ctx.opt_level));
    const price = opt[cur - 1].price + literal_price + (ll_price - ll_prev);
    assert(price < 1_000_000_000);
    if (price <= opt[cur].price) {
        const prev_match = opt[cur];
        opt[cur] = opt[cur - 1];
        opt[cur].litlen = litlen;
        opt[cur].price = price;
        if (ctx.opt_level >= 1 and prev_match.litlen == 0) {
            const ll_inc_one = llIncPrice(ctx.state, 1, ctx.opt_level);
            if (ll_inc_one < 0 and ip_pos + cur < ctx.iend) {
                const next_literal_price: i32 = @intCast(rawLiteralsCost(
                    ctx.state,
                    ctx.source,
                    ip_pos + cur,
                    1,
                    ctx.opt_level,
                ));
                const with_one_literal = prev_match.price + next_literal_price + ll_inc_one;
                const with_more_literals = price + next_literal_price +
                    llIncPrice(ctx.state, litlen + 1, ctx.opt_level);
                if (with_one_literal < with_more_literals and
                    with_one_literal < opt[cur + 1].price)
                {
                    const prev = cur - prev_match.mlen;
                    const new_reps = newRep(
                        opt[prev].rep,
                        prev_match.off,
                        opt[prev].litlen == 0,
                    );
                    opt[cur + 1] = prev_match;
                    opt[cur + 1].rep = new_reps;
                    opt[cur + 1].litlen = 1;
                    opt[cur + 1].price = with_one_literal;
                    if (last_pos.* < cur + 1) last_pos.* = cur + 1;
                }
            }
        }
    }
}

/// The match-price loop at `cur` (`zstd_opt.c:1291-1340`). Only `btopt`
/// (`optLevel` 0) breaks early on a worse price.
fn priceMatchesAt(
    ctx: *Ctx,
    opt: []Optimal,
    matches: []const Match,
    nb_matches: u32,
    cur: u32,
    base_price: i32,
    last_pos_ptr: *u32,
    min_match: u32,
) void {
    var match_nb: u32 = 0;
    while (match_nb < nb_matches) : (match_nb += 1) {
        const offset = matches[match_nb].off;
        const last_ml = matches[match_nb].len;
        const start_ml: u32 = if (match_nb > 0) matches[match_nb - 1].len + 1 else min_match;
        var mlen: u32 = last_ml;
        while (true) {
            const pos = cur + mlen;
            const price = base_price + @as(i32, @intCast(getMatchPrice(
                ctx.state,
                offset,
                mlen,
                ctx.opt_level,
            )));
            if (pos > last_pos_ptr.* or price < opt[pos].price) {
                while (last_pos_ptr.* < pos) {
                    last_pos_ptr.* += 1;
                    opt[last_pos_ptr.*].price = max_price;
                    opt[last_pos_ptr.*].litlen = 1;
                }
                opt[pos].mlen = mlen;
                opt[pos].off = offset;
                opt[pos].litlen = 0;
                opt[pos].price = price;
            } else {
                if (ctx.opt_level == 0) break;
            }
            if (mlen == start_ml) break;
            mlen -= 1;
        }
    }
    opt[last_pos_ptr.* + 1].price = max_price;
}

/// The result of the forward pass: the shortest path's entry point, stored
/// in the C's `(cur, last_pos, lastStretch)` triple.
const PathStart = struct {
    cur: u32,
    last_pos: u32,
    last_stretch: Optimal,
};

/// Emit the shortest path (`zstd_opt.c:1340-1434`): update the rep history,
/// write the sequences into `store`, fold their statistics, and refresh the
/// base prices. Returns the new `ip_pos`.
fn emitShortestPath(
    ctx: *Ctx,
    store: *Store,
    opt: []Optimal,
    rep: *[3]u32,
    ip_pos_in: usize,
    anchor: *usize,
    path: PathStart,
) usize {
    const last_stretch = path.last_stretch;
    var cur = path.cur;
    assert(opt[0].mlen == 0);
    assert(path.last_pos >= last_stretch.mlen);
    assert(cur == path.last_pos - last_stretch.mlen);
    var ip_pos = ip_pos_in;
    if (last_stretch.mlen == 0) {
        assert(last_stretch.litlen == (ip_pos - anchor.*) + path.last_pos);
        ip_pos += path.last_pos;
        return ip_pos;
    }
    assert(last_stretch.off > 0);
    if (last_stretch.litlen == 0) {
        rep.* = newRep(opt[cur].rep, last_stretch.off, opt[cur].litlen == 0);
    } else {
        rep.* = last_stretch.rep;
        assert(cur >= last_stretch.litlen);
        cur -= last_stretch.litlen;
    }
    const store_end = cur + 2;
    var store_start = store_end;
    var stretch_pos = cur;
    assert(store_end < opt_size);
    if (last_stretch.litlen > 0) {
        opt[store_end].litlen = last_stretch.litlen;
        opt[store_end].mlen = 0;
        store_start = store_end - 1;
        opt[store_start] = last_stretch;
    }
    {
        opt[store_end] = last_stretch;
        store_start = store_end;
    }
    while (true) {
        const next_stretch = opt[stretch_pos];
        opt[store_start].litlen = next_stretch.litlen;
        if (next_stretch.mlen == 0) break;
        store_start -= 1;
        opt[store_start] = next_stretch;
        assert(next_stretch.litlen + next_stretch.mlen <= stretch_pos);
        stretch_pos -= next_stretch.litlen + next_stretch.mlen;
    }
    var store_pos = store_start;
    while (store_pos <= store_end) : (store_pos += 1) {
        const llen = opt[store_pos].litlen;
        const mlen = opt[store_pos].mlen;
        const off_base = opt[store_pos].off;
        const advance = llen + mlen;
        if (mlen == 0) {
            assert(store_pos == store_end);
            ip_pos = anchor.* + llen;
            continue;
        }
        assert(anchor.* + llen <= ctx.iend);
        updateStats(ctx.state, llen, ctx.source, anchor.*, off_base, mlen);
        store.append(ctx.source, anchor.*, anchor.* + llen, off_base, mlen);
        anchor.* += advance;
        ip_pos = anchor.*;
    }
    setBasePrices(ctx.state, ctx.opt_level);
    return ip_pos;
}

/// The forward pass and shortest-path resolution of the optimal parser.
fn optGeneric(
    ctx: *Ctx,
    store: *Store,
    rep: *[3]u32,
    block_start: usize,
    block_size: usize,
) void {
    const state = ctx.state;
    const source = ctx.source;
    const iend = block_start + block_size;
    const prefix_start: usize = state.dict_limit_v - window_start_index - ctx.base_shift;
    var anchor: usize = block_start;
    var ip_pos: usize = block_start;
    if (ip_pos == prefix_start) ip_pos += 1;
    rescaleFreqs(state, source[block_start..][0..block_size], block_size, ctx.opt_level);
    var next_to_update3 = state.next_to_update;
    const opt = state.price_table[0..];
    const matches = state.match_table[0..];
    const min_match: u32 = if (ctx.mls == 3) 3 else 4;
    const sufficient_len: u32 = @intCast(@min(@as(usize, ctx.params.target_length), opt_num - 1));

    while (ip_pos + 8 < iend) {
        const litlen: u32 = @intCast(ip_pos - anchor);
        const ll0 = litlen == 0;
        var nb_matches = getAllMatches(
            ctx,
            matches,
            &next_to_update3,
            ip_pos,
            iend,
            rep,
            ll0,
            min_match,
        );
        if (nb_matches == 0) {
            ip_pos += 1;
            continue;
        }

        opt[0].mlen = 0;
        opt[0].litlen = litlen;
        opt[0].off = 0;
        opt[0].rep = rep.*;
        opt[0].price = @intCast(litLengthPrice(state, litlen, ctx.opt_level));
        const longest_match = matches[nb_matches - 1].len;
        const max_off_base = matches[nb_matches - 1].off;
        const path: PathStart = blk: {
            if (longest_match > sufficient_len) {
                break :blk .{
                    .cur = 0,
                    .last_pos = longest_match,
                    .last_stretch = .{
                        .price = 0,
                        .off = max_off_base,
                        .mlen = longest_match,
                        .litlen = 0,
                        .rep = .{ 0, 0, 0 },
                    },
                };
            }
            var pos: u32 = 1;
            while (pos < min_match) : (pos += 1) {
                opt[pos].price = max_price;
                opt[pos].mlen = 0;
                opt[pos].litlen = litlen + pos;
            }
            var match_nb: u32 = 0;
            while (match_nb < nb_matches) : (match_nb += 1) {
                const off_base = matches[match_nb].off;
                const end = matches[match_nb].len;
                while (pos <= end) : (pos += 1) {
                    const match_price: i32 = @intCast(getMatchPrice(
                        state,
                        off_base,
                        pos,
                        ctx.opt_level,
                    ));
                    opt[pos].mlen = pos;
                    opt[pos].off = off_base;
                    opt[pos].litlen = 0;
                    opt[pos].price = opt[0].price + match_price +
                        @as(i32, @intCast(litLengthPrice(state, 0, ctx.opt_level)));
                }
            }
            var last_pos: u32 = pos - 1;
            opt[pos].price = max_price;
            var cur: u32 = 1;
            while (cur <= last_pos) : (cur += 1) {
                const inr_pos = ip_pos + cur;
                relaxLiteral(ctx, opt, cur, ip_pos, &last_pos);
                assert(cur >= opt[cur].mlen);
                if (opt[cur].litlen == 0) {
                    const prev = cur - opt[cur].mlen;
                    opt[cur].rep = newRep(
                        opt[prev].rep,
                        opt[cur].off,
                        opt[prev].litlen == 0,
                    );
                }
                if (inr_pos > iend - 8) continue;
                if (cur == last_pos) break;
                if (ctx.opt_level == 0 and
                    opt[cur + 1].price <= opt[cur].price + (bitcost_multiplier / 2))
                {
                    continue;
                }
                assert(opt[cur].price >= 0);
                const cur_ll0 = opt[cur].litlen == 0;
                const base_price = opt[cur].price +
                    @as(i32, @intCast(litLengthPrice(state, 0, ctx.opt_level)));
                nb_matches = getAllMatches(
                    ctx,
                    matches,
                    &next_to_update3,
                    inr_pos,
                    iend,
                    &opt[cur].rep,
                    cur_ll0,
                    min_match,
                );
                if (nb_matches == 0) continue;
                const longest_ml = matches[nb_matches - 1].len;
                if (longest_ml > sufficient_len or
                    cur + longest_ml >= opt_num or
                    inr_pos + longest_ml >= iend)
                {
                    break :blk .{
                        .cur = cur,
                        .last_pos = cur + longest_ml,
                        .last_stretch = .{
                            .price = 0,
                            .off = matches[nb_matches - 1].off,
                            .mlen = longest_ml,
                            .litlen = 0,
                            .rep = .{ 0, 0, 0 },
                        },
                    };
                }
                priceMatchesAt(
                    ctx,
                    opt,
                    matches,
                    nb_matches,
                    cur,
                    base_price,
                    &last_pos,
                    min_match,
                );
            }
            const last_stretch = opt[last_pos];
            assert(cur >= last_stretch.mlen);
            break :blk .{
                .cur = last_pos - last_stretch.mlen,
                .last_pos = last_pos,
                .last_stretch = last_stretch,
            };
        };
        ip_pos = emitShortestPath(
            ctx,
            store,
            opt,
            rep,
            ip_pos,
            &anchor,
            path,
        );
    }
    store.appendTrailing(source, anchor, iend);
}

/// Scan one block with the optimal parser (`ZSTD_compressBlock_btopt` /
/// `ZSTD_compressBlock_btultra` / `ZSTD_compressBlock_btultra2`,
/// `zstd_opt.c:1446-1545`): `optLevel` 0 for `btopt`, 2 for `btultra`, and
/// `btultra2`'s two-pass first block on top of `optLevel` 2. `hash_table`,
/// `chain_table`, and `hash3_table` are the frame's tables: the block layer
/// sizes them from the frame parameters and zeroes them at frame start.
pub fn find(
    source: []const u8,
    block_start: usize,
    block_size: usize,
    params: Params,
    hash_table: []u32,
    chain_table: []u32,
    hash3_table: []u32,
    state: *State,
    base_shift: *u32,
    rep: *[3]u32,
    store: *Store,
) void {
    assert(block_size > 0);
    assert(block_start + block_size <= source.len);
    assert(hash_table.len == @as(usize, 1) << @intCast(params.hash_log));
    assert(chain_table.len == @as(usize, 1) << @intCast(params.chain_log));
    const window_size: u32 = @as(u32, 1) << @intCast(params.window_log);
    const iend = block_start + block_size;
    const shift = base_shift.*;
    // `ZSTD_window_enforceMaxDist(ms->window, ip, maxDist, ...)`
    // (`zstd_compress.c:4629`): with no dictionary loaded the block-start
    // index sets the low-limit floor (`blockEndIdx > maxDist` when `ip` is the
    // block's first byte); the match finder's own window pulls it forward
    // per position. For frames inside the window the block-start floor and
    // the earlier block-end floor coincide; above the window the block-start
    // floor is the C's exact bound (pinned by the 4.5/8.4-MiB rows).
    const block_v: u32 = @intCast(block_start + window_start_index + shift);
    if (block_v > window_size) {
        const new_low = block_v - window_size;
        if (state.low_limit_v < new_low) state.low_limit_v = new_low;
        if (state.dict_limit_v < state.low_limit_v) state.dict_limit_v = state.low_limit_v;
    }
    if (state.next_to_update < state.low_limit_v) state.next_to_update = state.low_limit_v;
    if (block_v > state.next_to_update + 384) {
        const excess = block_v - state.next_to_update - 384;
        state.next_to_update = block_v - @min(192, excess);
    }
    const mls: u3 = @intCast(@min(@max(params.mls, 3), 6));
    const hash_log3: u6 = if (params.mls == 3)
        @intCast(@min(@as(u7, 17), @as(u7, params.window_log)))
    else
        0;
    if (hash_log3 > 0) {
        assert(@as(usize, 1) << @intCast(hash_log3) <= hash3_table.len);
    }
    state.hash_log3 = hash_log3;
    const opt_level: u2 = if (@backingInt(params.strategy) >=
        @backingInt(Strategy.btultra)) 2 else 0;
    var ctx: Ctx = .{
        .source = source,
        .iend = iend,
        .params = params,
        .hash_table = hash_table,
        .chain_table = chain_table,
        .hash3_table = hash3_table,
        .state = state,
        .window_size = window_size,
        .mls = mls,
        .opt_level = opt_level,
        .sufficient_len = @intCast(@min(@as(usize, params.target_length), opt_num - 1)),
        .bt_log = @intCast(params.chain_log - 1),
        .bt_mask = (@as(u32, 1) << @intCast(params.chain_log - 1)) - 1,
        .base_shift = shift,
    };
    // `ZSTD_compressBlock_btultra2` (`zstd_opt.c:1517-1545`): on the first
    // block of a frame, with no dictionary, no LDM, no prior stats, and a
    // source over `ZSTD_PREDEF_THRESHOLD`, run a throwaway `opt2` pass to
    // seed the price model, reset the token store and the window cursor, and
    // parse the block again with the seeded statistics. The window's base
    // shifts back by the block size (`base -= srcSize`), so the second pass
    // runs at virtual indices offset by `base_shift` while the first pass's
    // stale table entries sit below the new `lowLimit`; the shift persists
    // for the rest of the frame (the C's base pointer stays moved).
    const curr_v: u32 = @intCast(block_start + window_start_index + shift);
    const two_pass = params.strategy == .btultra2 and
        state.lit_length_sum == 0 and
        state.dict_limit_v == state.low_limit_v and
        curr_v == state.dict_limit_v and
        block_size > predef_threshold;
    if (two_pass) {
        var tmp_rep = rep.*;
        optGeneric(&ctx, store, &tmp_rep, block_start, block_size);
        store.literals_len = 0;
        store.sequence_count = 0;
        base_shift.* = shift + @as(u32, @intCast(block_size));
        state.dict_limit_v += @intCast(block_size);
        state.low_limit_v = state.dict_limit_v;
        state.next_to_update = state.dict_limit_v;
        ctx.base_shift = base_shift.*;
    }
    optGeneric(&ctx, store, rep, block_start, block_size);
}

// ---------------------------------------------------------------------------
// Tests. Spec: docs/specs/rfc8878-zstd.txt §3.1.1.4 (offsets),
// §3.1.1.5 (the repeat offsets). The unit vectors pin the C v1.5.7's
// fixed-point price arithmetic and the HC3 path, the two places where a
// silent arithmetic difference would only show up as a byte divergence on
// the fixture and oracle rows.
// ---------------------------------------------------------------------------

test "the price model reproduces the C's fixed-point weights" {
    // `ZSTD_bitWeight` (`zstd_opt.c:43-46`): `highbit(stat + 1) * 256`.
    try testing.expectEqual(@as(u32, 0), bitWeight(0));
    try testing.expectEqual(@as(u32, 256), bitWeight(1));
    try testing.expectEqual(@as(u32, 512), bitWeight(3));
    try testing.expectEqual(@as(u32, 768), bitWeight(7));
    try testing.expectEqual(@as(u32, 2048), bitWeight(255));
    // `ZSTD_fracWeight` (`zstd_opt.c:51-62`): `highbit(stat + 1) * 256 +
    // ((stat + 1) << 8) >> highbit(stat + 1)`.
    try testing.expectEqual(@as(u32, 256), fracWeight(0));
    try testing.expectEqual(@as(u32, 512), fracWeight(1));
    try testing.expectEqual(@as(u32, 768), fracWeight(3));
    try testing.expectEqual(@as(u32, 1024), fracWeight(7));
    try testing.expectEqual(@as(u32, 2304), fracWeight(255));
    // `ZSTD_LLcode` and `ZSTD_MLcode` (`zstd_compress_internal.h:584-613`).
    try testing.expectEqual(@as(u32, 0), llCode(0));
    try testing.expectEqual(@as(u32, 16), llCode(16));
    try testing.expectEqual(@as(u32, 35), llCode(131072 - 1));
    try testing.expectEqual(@as(u32, 0), mlCode(0));
    try testing.expectEqual(@as(u32, 32), mlCode(32));
    try testing.expectEqual(@as(u32, 42), mlCode(127));
    try testing.expectEqual(@as(u32, 36 + 7), mlCode(128));
    try testing.expectEqual(@as(u32, 52), mlCode(65536));
}

test "the price model's predef and dynamic paths match the C" {
    var state: State = undefined;
    var hash3: [1 << 14]u32 = @splat(0);
    init(&state, &hash3);
    // A source of at most 8 bytes sets `price_type = predef`
    // (`ZSTD_PREDEF_THRESHOLD`, `zstd_opt.c:23,140-143`): literal length
    // price is `WEIGHT(litLength)` and a match is
    // `WEIGHT(mlBase) + (16 + offCode) * 256`.
    rescaleFreqs(&state, "aaaaab", 6, 0);
    try testing.expectEqual(PriceType.predef, state.price_type);
    try testing.expectEqual(@as(u32, 512), litLengthPrice(&state, 4, 0));
    // offBase 2 -> offCode 1; matchLength 5 -> mlBase 2 -> WEIGHT(2) = 256;
    // (16 + 1) * 256 = 4352; total 4608.
    try testing.expectEqual(@as(u32, 4608), getMatchPrice(&state, 2, 5, 0));

    // A longer source seeds the literal histogram and the base LL/ML/OF
    // tables (`zstd_opt.c:180-220`). Ten 'a's: litFreq['a'] = 1, litSum = 1.
    // A fresh state is the first-block case; the state above already holds
    // the predef block's base tables, which would take the downscale branch.
    init(&state, &hash3);
    const dynamic_source = "aaaaaaaaaa";
    rescaleFreqs(&state, dynamic_source, 10, 0);
    try testing.expectEqual(PriceType.dynamic, state.price_type);
    try testing.expectEqual(@as(u32, 1), state.lit_sum);
    try testing.expectEqual(@as(u32, 40), state.lit_length_sum);
    try testing.expectEqual(@as(u32, 53), state.match_length_sum);
    try testing.expectEqual(@as(u32, 53), state.off_code_sum);
    try testing.expectEqual(@as(u32, 256), state.lit_sum_base_price);
    try testing.expectEqual(@as(u32, 1280), state.lit_length_sum_base_price);
    // LL code 0 carries 4 base counts, so LL(0) = 0 + 1280 - 512 = 768.
    try testing.expectEqual(@as(u32, 768), litLengthPrice(&state, 0, 0));
    // LL code 16 carries 1 base count and 1 extra bit: 256 + 1280 - 256.
    try testing.expectEqual(@as(u32, 1280), litLengthPrice(&state, 16, 0));
    // One literal 'a': the clamped-to-zero literal price leaves
    // litSumBasePrice * 1 = 256.
    try testing.expectEqual(@as(u32, 256), rawLiteralsCost(&state, dynamic_source, 0, 1, 0));
    // offBase 4 -> offCode 2; matchLength 3 -> mlBase 0.
    // offset: 2*256 + 1280 - WEIGHT(offCodeFreq[2] = 1) = 1536;
    // length: 0 + 1280 - WEIGHT(matchLengthFreq[0] = 1) = 1024;
    // plus BITCOST_MULTIPLIER / 5 = 51 -> 2611.
    try testing.expectEqual(@as(u32, 2611), getMatchPrice(&state, 4, 3, 0));
    // The same distribution at `btultra`'s optLevel 2: fractional weights.
    // litSumBasePrice = fracWeight(1) = 768; litLengthSumBasePrice =
    // fracWeight(40); matchLengthSumBasePrice = fracWeight(53);
    // offCodeSumBasePrice = fracWeight(53). The predef path's WEIGHT(4) is
    // fracWeight(4) = highbit(5)*256 + (5<<8)>>2 = 512 + 320 = 832.
    init(&state, &hash3);
    rescaleFreqs(&state, "aaaaab", 6, 2);
    try testing.expectEqual(@as(u32, 832), litLengthPrice(&state, 4, 2));
    try testing.expectEqual(@as(u32, 4352 + 640), getMatchPrice(&state, 2, 5, 2));
}

test "the HC3 finder finds a 3-byte match at minMatch 3" {
    // Level 12's <= 16-KiB row has minMatch 3 and uses `hashTable3`; the
    // source repeats "abc" every four bytes with a unique separator so the
    // 4-byte main hash finds nothing but the 3-byte match at distance 4
    // exists (`zstd_opt.c:690-720`). The frames are far outside the window,
    // so no repcode candidate masks the HC3 path.
    var source: [64]u8 = undefined;
    var index: usize = 0;
    var separator: u8 = 0;
    while (index + 4 <= source.len) : (index += 4) {
        source[index] = 'a';
        source[index + 1] = 'b';
        source[index + 2] = 'c';
        source[index + 3] = separator;
        separator += 1;
    }
    const params: Params = .forSource(12, source.len);
    try testing.expectEqual(Strategy.btopt, params.strategy);
    try testing.expectEqual(@as(u3, 3), params.mls);
    var state: State = undefined;
    var hash3: [1 << 14]u32 = @splat(0);
    init(&state, &hash3);
    state.hash_log3 = @intCast(@min(17, @as(u7, params.window_log)));
    var long_table: [1 << 14]u32 = @splat(0);
    var chain_table: [1 << 15]u32 = @splat(0);
    const hash_len: usize = @as(usize, 1) << @intCast(params.hash_log);
    const chain_len: usize = @as(usize, 1) << @intCast(params.chain_log);
    var ctx: Ctx = .{
        .source = &source,
        .iend = source.len,
        .params = params,
        .hash_table = long_table[0..hash_len],
        .chain_table = chain_table[0..chain_len],
        .hash3_table = &hash3,
        .state = &state,
        .window_size = @as(u32, 1) << @intCast(params.window_log),
        .mls = 3,
        .opt_level = 0,
        .sufficient_len = 24,
        .bt_log = @intCast(params.chain_log - 1),
        .bt_mask = (@as(u32, 1) << @intCast(params.chain_log - 1)) - 1,
        .base_shift = 0,
    };
    var matches: [opt_size]Match = undefined;
    var next_to_update3 = state.next_to_update;
    const rep = [3]u32{ 1000, 2000, 3000 };
    const found = getAllMatches(
        &ctx,
        &matches,
        &next_to_update3,
        4,
        source.len,
        &rep,
        false,
        3,
    );
    try testing.expectEqual(@as(u32, 1), found);
    try testing.expectEqual(@as(u32, 7), matches[0].off);
    try testing.expectEqual(@as(u32, 3), matches[0].len);
}

test "levels 11 through 19 select the recorded clevels rows by size class" {
    // The four `clevels.h` rows and `ZSTD_adjustCParams_internal`'s shrink
    // and clamp order, recorded from the pinned CLI's
    // `zstd --show-default-cparams -N FILE` at the class boundaries.
    const Case = struct { u8, usize, u6, u6, u6, u6, u3, u16, Strategy };
    const cases = [_]Case{
        // Level 11.
        .{ 11, 100, 10, 8, 8, 3, 4, 12, .btopt },
        .{ 11, 16384, 14, 15, 14, 3, 4, 12, .btopt },
        .{ 11, 16385, 15, 16, 16, 5, 4, 8, .btlazy2 },
        .{ 11, 131072, 17, 17, 17, 5, 4, 8, .btlazy2 },
        .{ 11, 131073, 18, 18, 19, 5, 4, 12, .btlazy2 },
        .{ 11, 262144, 18, 18, 19, 5, 4, 12, .btlazy2 },
        .{ 11, 262145, 19, 19, 20, 6, 5, 16, .lazy2 },
        // Level 12.
        .{ 12, 100, 10, 8, 8, 4, 3, 24, .btopt },
        .{ 12, 16384, 14, 15, 14, 4, 3, 24, .btopt },
        .{ 12, 16385, 15, 16, 16, 7, 4, 12, .btlazy2 },
        .{ 12, 131072, 17, 18, 17, 7, 4, 12, .btlazy2 },
        .{ 12, 131073, 18, 19, 19, 7, 4, 12, .btlazy2 },
        .{ 12, 262144, 18, 19, 19, 7, 4, 12, .btlazy2 },
        .{ 12, 262145, 19, 19, 20, 6, 5, 32, .lazy2 },
        // Level 13.
        .{ 13, 100, 10, 8, 8, 5, 3, 32, .btultra },
        .{ 13, 16384, 14, 15, 14, 5, 3, 32, .btultra },
        .{ 13, 16385, 15, 16, 16, 3, 4, 12, .btopt },
        .{ 13, 131072, 17, 18, 17, 3, 4, 12, .btopt },
        .{ 13, 131073, 18, 18, 19, 4, 4, 16, .btopt },
        .{ 13, 262144, 18, 18, 19, 4, 4, 16, .btopt },
        .{ 13, 262145, 19, 20, 20, 4, 5, 32, .btlazy2 },
        // Level 14.
        .{ 14, 100, 10, 8, 8, 6, 3, 64, .btultra },
        .{ 14, 16384, 14, 15, 15, 6, 3, 64, .btultra },
        .{ 14, 16385, 15, 16, 16, 4, 3, 32, .btopt },
        .{ 14, 131072, 17, 18, 17, 4, 3, 32, .btopt },
        .{ 14, 131073, 18, 18, 19, 4, 3, 32, .btopt },
        .{ 14, 262144, 18, 18, 19, 4, 3, 32, .btopt },
        .{ 14, 262145, 19, 20, 20, 5, 5, 32, .btlazy2 },
        // Level 15.
        .{ 15, 100, 10, 8, 8, 7, 3, 256, .btultra },
        .{ 15, 16384, 14, 15, 15, 7, 3, 256, .btultra },
        .{ 15, 16385, 15, 16, 16, 6, 3, 256, .btopt },
        .{ 15, 131072, 17, 18, 17, 6, 3, 256, .btopt },
        .{ 15, 131073, 18, 18, 19, 6, 3, 128, .btopt },
        .{ 15, 262144, 18, 18, 19, 6, 3, 128, .btopt },
        .{ 15, 262145, 19, 20, 20, 6, 5, 32, .btlazy2 },
        // Level 16.
        .{ 16, 100, 10, 8, 8, 5, 3, 48, .btultra2 },
        .{ 16, 16384, 14, 15, 15, 5, 3, 48, .btultra2 },
        .{ 16, 16385, 15, 16, 16, 6, 3, 128, .btultra },
        .{ 16, 131072, 17, 18, 17, 6, 3, 128, .btultra },
        .{ 16, 131073, 18, 19, 19, 6, 3, 128, .btultra },
        .{ 16, 262144, 18, 19, 19, 6, 3, 128, .btultra },
        .{ 16, 262145, 19, 20, 20, 5, 5, 48, .btopt },
        // Level 17.
        .{ 17, 100, 10, 8, 8, 6, 3, 128, .btultra2 },
        .{ 17, 16384, 14, 15, 15, 6, 3, 128, .btultra2 },
        .{ 17, 16385, 15, 16, 16, 8, 3, 256, .btultra },
        .{ 17, 131072, 17, 18, 17, 8, 3, 256, .btultra },
        .{ 17, 131073, 18, 19, 19, 8, 3, 256, .btultra },
        .{ 17, 262144, 18, 19, 19, 8, 3, 256, .btultra },
        .{ 17, 262145, 19, 20, 20, 5, 4, 64, .btopt },
        // Level 18.
        .{ 18, 100, 10, 8, 8, 7, 3, 256, .btultra2 },
        .{ 18, 16384, 14, 15, 15, 7, 3, 256, .btultra2 },
        .{ 18, 16385, 15, 16, 16, 10, 3, 512, .btultra },
        .{ 18, 131072, 17, 18, 17, 10, 3, 512, .btultra },
        .{ 18, 131073, 18, 19, 19, 6, 3, 128, .btultra2 },
        .{ 18, 262144, 18, 19, 19, 6, 3, 128, .btultra2 },
        .{ 18, 262145, 19, 20, 20, 6, 3, 64, .btultra },
        // Level 19.
        .{ 19, 100, 10, 8, 8, 8, 3, 256, .btultra2 },
        .{ 19, 16384, 14, 15, 15, 8, 3, 256, .btultra2 },
        .{ 19, 16385, 15, 16, 16, 5, 3, 256, .btultra2 },
        .{ 19, 131072, 17, 18, 17, 5, 3, 256, .btultra2 },
        .{ 19, 131073, 18, 19, 19, 8, 3, 256, .btultra2 },
        .{ 19, 262144, 18, 19, 19, 8, 3, 256, .btultra2 },
        .{ 19, 262145, 19, 20, 20, 7, 3, 256, .btultra2 },
    };
    for (cases) |case| {
        const params: Params = .forSource(case[0], case[1]);
        try testing.expectEqual(case[2], params.window_log);
        try testing.expectEqual(case[3], params.chain_log);
        try testing.expectEqual(case[4], params.hash_log);
        try testing.expectEqual(case[5], params.search_log);
        try testing.expectEqual(case[6], params.mls);
        try testing.expectEqual(case[7], params.target_length);
        try testing.expectEqual(case[8], params.strategy);
    }
    // The streaming class (unknown source size) for levels 11-12 is the
    // default row at the caller's window; at the default window log 22 the
    // tables are the row's H22/H23 and C21/C22.
    const streaming11 = match_compress.forStreaming(11, 22);
    try testing.expectEqual(@as(u6, 22), streaming11.window_log);
    try testing.expectEqual(@as(u6, 21), streaming11.chain_log);
    try testing.expectEqual(@as(u6, 22), streaming11.hash_log);
    try testing.expectEqual(Strategy.lazy2, streaming11.strategy);
    const streaming12 = match_compress.forStreaming(12, 22);
    try testing.expectEqual(@as(u6, 22), streaming12.window_log);
    try testing.expectEqual(@as(u6, 22), streaming12.chain_log);
    try testing.expectEqual(@as(u6, 23), streaming12.hash_log);
    try testing.expectEqual(Strategy.lazy2, streaming12.strategy);
    // Levels 13-15 stream with the default row's btlazy2 class: C22/H22,
    // C22/H23, and C23/H23 at windowLog 22.
    const streaming13 = match_compress.forStreaming(13, 22);
    try testing.expectEqual(@as(u6, 22), streaming13.chain_log);
    try testing.expectEqual(@as(u6, 22), streaming13.hash_log);
    try testing.expectEqual(Strategy.btlazy2, streaming13.strategy);
    const streaming14 = match_compress.forStreaming(14, 22);
    try testing.expectEqual(@as(u6, 22), streaming14.chain_log);
    try testing.expectEqual(@as(u6, 23), streaming14.hash_log);
    try testing.expectEqual(Strategy.btlazy2, streaming14.strategy);
    const streaming15 = match_compress.forStreaming(15, 22);
    try testing.expectEqual(@as(u6, 23), streaming15.chain_log);
    try testing.expectEqual(@as(u6, 23), streaming15.hash_log);
    try testing.expectEqual(Strategy.btlazy2, streaming15.strategy);
    // Levels 16-19 stream with the default row's optimal-parser class: the
    // row's chain and hash at the caller's window (level 19's C24 clamps to
    // C23 at window 22 and stays C24 at window 23; level 16 is C22).
    const streaming16 = match_compress.forStreaming(16, 22);
    try testing.expectEqual(@as(u6, 22), streaming16.chain_log);
    try testing.expectEqual(@as(u6, 22), streaming16.hash_log);
    try testing.expectEqual(Strategy.btopt, streaming16.strategy);
    const streaming17 = match_compress.forStreaming(17, 23);
    try testing.expectEqual(@as(u6, 23), streaming17.chain_log);
    try testing.expectEqual(@as(u6, 22), streaming17.hash_log);
    try testing.expectEqual(Strategy.btopt, streaming17.strategy);
    const streaming18 = match_compress.forStreaming(18, 23);
    try testing.expectEqual(@as(u6, 23), streaming18.chain_log);
    try testing.expectEqual(@as(u6, 22), streaming18.hash_log);
    try testing.expectEqual(Strategy.btultra, streaming18.strategy);
    const streaming19 = match_compress.forStreaming(19, 23);
    try testing.expectEqual(@as(u6, 24), streaming19.chain_log);
    try testing.expectEqual(@as(u6, 22), streaming19.hash_log);
    try testing.expectEqual(Strategy.btultra2, streaming19.strategy);
    const streaming19_w22 = match_compress.forStreaming(19, 22);
    try testing.expectEqual(@as(u6, 23), streaming19_w22.chain_log);
}
