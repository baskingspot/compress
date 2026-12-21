//! The sequences section of a compressed block for the zstd encoder
//! (`§3.1.1.3.2`): the header (Number_of_Sequences and
//! Symbol_Compression_Modes), the per-alphabet tables, and the interleaved
//! backward bitstream.
//!
//! The writer is the inverse of `sequences.decode`, mode for mode: the
//! count's 1/2/3-byte forms, the four Compression_Modes (`§3.1.1.3.2.1`,
//! Table 15), the description writer that reproduces `§4.1.1`'s table, and
//! the bitstream whose fields run in the reverse of the decoder's read order
//! (`§3.1.1.3.2.1.2`). The per-alphabet choice is the C's fast-strategy
//! ladder (`ZSTD_selectEncodingType`, `zstd_compress_sequences.c:157-235`):
//! RLE when one code carries every sequence (Predefined instead at two or
//! fewer sequences), Repeat while the previous table is valid,
//! Predefined below the alphabet's `defaultNormLog` threshold or when the
//! distribution is skewed, FSE otherwise.
//!
//! Repeat_Mode is reachable only after a previous Compressed_Block with a
//! nonzero sequence count, and the C only marks a table "valid" for it when a
//! *dictionary* loaded it (`ZSTD_dictNCountRepeat`, `zstd_compress.c:5044-5058`);
//! a frame built without a dictionary therefore never selects it, and neither
//! does this writer. The mode is implemented and round-trips all the same.
//!
//! Format: docs/specs/rfc8878-zstd.txt
//! Lineage: facebook/zstd v1.5.7 `zstd_compress_sequences.c`
//! (`ZSTD_selectEncodingType`, `ZSTD_buildCTable`, `ZSTD_encodeSequences_body`);
//! attribution in THIRD_PARTY.md.

const std = @import("std");
const assert = std.debug.assert;
const DefaultPrng = std.Random.DefaultPrng;
const testing = std.testing;

const fastmem = @import("fastmem");

const bits = @import("bits.zig");
const common = @import("common.zig");
const fse = @import("fse.zig");
const fse_compress = @import("fse_compress.zig");
const golden = @import("golden.zig");
const sequences = @import("sequences.zig");

/// Everything the sequences encoder reports.
pub const Error = error{
    /// `target` cannot hold the section the writer produces.
    BufferTooSmall,
} || fse_compress.Error;

/// One sequence, as the section carries it (`§3.1.1.3.2.1.1`): the literals
/// it copies, the match it copies, and the offset_value it copies them from.
/// The code tables are derived from these, so a caller never states a code
/// that disagrees with its value.
pub const Sequence = struct {
    /// The literals length: Table 16's codes 0-35, 0 to 131071 bytes.
    literals_length: u32,
    /// The match length: Table 17's codes 0-52, 3 to 131074 bytes.
    match_length: u32,
    /// `Offset_Value = (1 << offsetCode) + readNBits(offsetCode)`
    /// (`§3.1.1.3.2.1.1`), so a real offset is this minus 3
    /// (`§3.1.1.5`).
    offset_value: u32,
};

/// `§3.1.1.3.2.1.1` — the shortest match a sequence can carry: Table 17's
/// code 0 baseline.
pub const min_match_length: u32 = 3;

/// The alphabets, in the section's own order (`§3.1.1.3.2`): the header's
/// `[Literals_Length_Table] [Offset_Table] [Match_Length_Table]`, the
/// bitstream's initial-state order, and the flush order.
const Alphabet = sequences.Alphabet;
const alphabet_count = sequences.alphabet_count;

/// The sequences layer's cross-block state (`§3.1.1.3`): the three tables a
/// Repeat_Mode reuses. One per frame, threaded through the block loop; only a
/// Compressed_Block with a nonzero sequence count updates it, which is the
/// decoder's own rule.
pub const State = struct {
    /// Storage for the tables a block builds (the FSE_Compressed mode),
    /// double-buffered per alphabet: a block always builds into the slot
    /// `active` does not name, so an abandoned block — one the block layer
    /// reverts to Raw or RLE — never overwrites the table a later
    /// Repeat_Mode may reuse, and the revert restores only the small fields
    /// (`Header`), never the 12 KiB of table storage.
    built: std.EnumArray(Alphabet, [2]fse_compress.Table),
    /// Which of each alphabet's two slots `tables` may resolve into. A
    /// build flips its alphabet's slot as it publishes the new table.
    active: std.EnumArray(Alphabet, u1),
    /// What each alphabet last resolved to, `null` until the frame's first
    /// sequences section with a nonzero count. Repeat_Mode reuses it, the way
    /// the decoder reuses its own resolved table.
    tables: std.EnumArray(Alphabet, ?Resolved),
    /// The C's `FSE_repeat` state per alphabet (`fse.h`): `none` (no table to
    /// repeat), `check` (a table this frame built or a dictionary promoted
    /// with incomplete statistics — the cost model may test its cost and
    /// repeat it), or `valid` (a dictionary table covering the whole
    /// alphabet, which the fast heuristic may reuse blindly). The heuristic
    /// path consults only `valid`; the cost model for lazy and above treats
    /// both `valid` and `check` as repeatable.
    repeat: std.EnumArray(Alphabet, Repeat),

    /// A frame state before its first sequences section: no table resolved,
    /// both slots free, and no alphabet promoted.
    pub const empty: State = .{
        .built = .initUndefined(),
        .active = .initFill(0),
        .tables = .initFill(null),
        .repeat = .initFill(.none),
    };

    /// The state's mutable fields apart from the table storage: everything a
    /// block's entropy attempt may redirect. The block layer snapshots one
    /// before the attempt and restores it for a block it does not keep; the
    /// `built` slots need no snapshot because an attempt writes only the
    /// inactive slots, which no live entry of `tables` resolves into.
    pub const Header = struct {
        active: std.EnumArray(Alphabet, u1),
        tables: std.EnumArray(Alphabet, ?Resolved),
        repeat: std.EnumArray(Alphabet, Repeat),
    };

    /// The state's current header, for the block layer's pre-attempt snapshot.
    pub fn header(state: *const State) Header {
        return .{
            .active = state.active,
            .tables = state.tables,
            .repeat = state.repeat,
        };
    }

    /// Restore a snapshotted header: the revert half of a block the ladder
    /// did not keep. The tables the snapshot's entries point into are the
    /// active slots, which the abandoned attempt never wrote.
    pub fn restore(state: *State, saved: *const Header) void {
        state.active = saved.active;
        state.tables = saved.tables;
        state.repeat = saved.repeat;
    }
};

/// `FSE_repeat` (`fse.h`): whether a previous table may be repeated, and how
/// much the encoder trusts it.
pub const Repeat = enum { none, check, valid };

/// What one alphabet resolved to (`§3.1.1.3.2.1`'s four modes, from the
/// encoder's side): the decoder's own resolved table, which Repeat_Mode
/// reuses — "The table used in the previous Compressed_Block with
/// Number_Of_Sequences > 0 will be used again ... Note that this includes
/// RLE_Mode ... It also includes Predefined_Mode".
pub const Resolved = union(enum) {
    /// Predefined_Mode: the shared `§3.1.1.3.2.2` table, no bytes on the
    /// wire.
    predefined,
    /// RLE_Mode: one symbol, whose cell reads zero bits, so the state never
    /// moves and the encoder writes nothing for it.
    rle: u8,
    /// FSE_Compressed_Mode: the table this block built.
    fse: *const fse_compress.Table,
};

/// The table an alphabet's state machine runs on, `null` for RLE_Mode's
/// zero-bit cell.
fn machineOf(resolved: Resolved, alphabet: Alphabet) ?*const fse_compress.Table {
    return switch (resolved) {
        .predefined => &predefined_tables[@backingInt(alphabet)],
        .rle => null,
        .fse => |table| table,
    };
}

/// `§3.1.1.3.2.1.2` — the states' flush order, the reverse of the decoder's
/// initial-state reads: "Literals_Length_State, followed by Offset_State, and
/// finally Match_Length_State".
const flush_order = [alphabet_count]Alphabet{ .match_lengths, .offsets, .literals_lengths };

/// The per-alphabet table descriptions' order (`§3.1.1.3.2`).
const description_order = [alphabet_count]Alphabet{
    .literals_lengths,
    .offsets,
    .match_lengths,
};

/// The Predefined_Mode tables (`§3.1.1.3.2.2`), built once at comptime: a
/// Predefined alphabet costs no per-block table work.
const predefined_tables: [alphabet_count]fse_compress.Table = blk: {
    @setEvalBranchQuota(100_000);
    var tables: [alphabet_count]fse_compress.Table = undefined;
    const specs = .{
        .{
            .distribution = &sequences.literals_length_distribution,
            .accuracy_log = 6,
        },
        .{
            .distribution = &sequences.offset_distribution,
            .accuracy_log = 5,
        },
        .{
            .distribution = &sequences.match_length_distribution,
            .accuracy_log = 6,
        },
    };
    for (specs, 0..) |spec, index| {
        var norm: fse_compress.Norm = .{
            .counts = @splat(0),
            .symbol_count = @intCast(spec.distribution.len),
            .accuracy_log = spec.accuracy_log,
        };
        for (spec.distribution, 0..) |count, symbol| norm.counts[symbol] = count;
        tables[index] = fse_compress.buildTable(norm);
    }
    break :blk tables;
};

/// One alphabet's context (`§3.1.1.3.2.1`, Table 15; `§3.1.1.3.2.2`).
const AlphabetSpec = struct {
    /// The alphabet's last code.
    symbol_value_max: u16,
    /// "the maximum allowed accuracy log for literals length code and match
    /// length code tables is 9, and the maximum accuracy log for the offset
    /// code table is 8".
    accuracy_log_max: u5,
    /// The Predefined_Mode distribution's accuracy log, which is also
    /// `defaultNormLog` in the C's selection rule.
    accuracy_log_default: u5,
    /// `DefaultMaxOff`: the largest offset code the predefined distribution
    /// covers, past which Predefined_Mode is not allowed.
    default_symbol_max: u16,
    codes: []const sequences.Code,
};

const alphabet_specs = [alphabet_count]AlphabetSpec{
    .{
        .symbol_value_max = sequences.literals_length_code_max,
        .accuracy_log_max = 9,
        .accuracy_log_default = 6,
        .default_symbol_max = sequences.literals_length_code_max,
        .codes = &sequences.literals_length_codes,
    },
    .{
        .symbol_value_max = sequences.offset_code_max,
        .accuracy_log_max = 8,
        .accuracy_log_default = 5,
        .default_symbol_max = 28,
        .codes = &sequences.offset_codes,
    },
    .{
        .symbol_value_max = sequences.match_length_code_max,
        .accuracy_log_max = 9,
        .accuracy_log_default = 6,
        .default_symbol_max = sequences.match_length_code_max,
        .codes = &sequences.match_length_codes,
    },
};

fn specOf(alphabet: Alphabet) AlphabetSpec {
    return alphabet_specs[@backingInt(alphabet)];
}

/// The C's `LL_deltaCode` (`zstd_compress_internal.h:1010`): the code a
/// literals length above 63 maps to, `highbit(length) + 19`.
const literals_length_code_delta: u8 = 19;

/// The C's `ML_deltaCode` (`zstd_compress_internal.h:1041`): the code a match
/// length above 130 maps to, `highbit(length - 3) + 36`.
const match_length_code_delta: u8 = 36;

/// The literals length each value maps to (`ZSTD_LLcode`,
/// `zstd_compress_internal.h:1000-1012`): a table under 64, and
/// `highbit(length) + 19` above it.
fn literalsLengthCode(value: u32) u8 {
    if (value > 63) return highBit(value) + literals_length_code_delta;
    return literals_length_code_table[value];
}

/// The match length each value maps to (`ZSTD_MLcode`,
/// `zstd_compress_internal.h:1026-1041`): the table is indexed by the match
/// length less Table 17's code 0 baseline, and above 130 the code is
/// `highbit(base) + 36`.
fn matchLengthCode(match_length: u32) u8 {
    assert(match_length >= min_match_length);
    const base = match_length - min_match_length;
    if (base > 127) return highBit(base) + match_length_code_delta;
    return match_length_code_table[base];
}

/// `§3.1.1.3.2.1.1` — "Offset_Value = (1 << offsetCode) + readNBits(offsetCode)",
/// so the code is the value's highest set bit and the extra bits are the code
/// itself. A value of 1-3 is a repeat code (`§3.1.1.5`), which is the wire's
/// business, not the code table's: the code and the extra bits are the same
/// either way.
fn offsetCode(offset_value: u32) u5 {
    assert(offset_value >= 1);
    return highBit(offset_value);
}

/// The code a value maps to: the first band of `codes` whose range holds it.
/// The comptime tables below invert the band tables with this, so the two can
/// never disagree.
fn bandOf(codes: []const sequences.Code, value: u32) u8 {
    for (codes, 0..) |code, index| {
        const top = code.baseline + (@as(u32, 1) << code.extra_bits) - 1;
        if (value <= top) return @intCast(index);
    }
    unreachable;
}

/// Table 16's codes for lengths 0-63, derived from the band table itself.
const literals_length_code_table: [64]u8 = blk: {
    @setEvalBranchQuota(10_000);
    var table: [64]u8 = undefined;
    for (&table, 0..) |*slot, length| slot.* = bandOf(&sequences.literals_length_codes, length);
    break :blk table;
};

/// Table 17's codes for match lengths 3-130, indexed by the length less 3.
const match_length_code_table: [128]u8 = blk: {
    @setEvalBranchQuota(10_000);
    var table: [128]u8 = undefined;
    for (&table, 0..) |*slot, base| {
        slot.* = bandOf(&sequences.match_length_codes, base + min_match_length);
    }
    break :blk table;
};

/// The three codes a sequence maps to (`ZSTD_seqToCodes`,
/// `zstd_compress.c:2700-2717`).
const Codes = struct {
    literals_lengths: u8,
    offsets: u5,
    match_lengths: u8,
};

fn codesOf(sequence: Sequence) Codes {
    return .{
        .literals_lengths = literalsLengthCode(sequence.literals_length),
        .offsets = offsetCode(sequence.offset_value),
        .match_lengths = matchLengthCode(sequence.match_length),
    };
}

/// One alphabet's histogram over a block's codes.
const Stats = struct {
    counts: [sequences.match_length_code_max + 1]u32 = @splat(0),
    /// The largest code present.
    max_code: u16 = 0,
    /// The largest count: the C's `HIST_count` return.
    most_frequent: u32 = 0,

    fn add(stats: *Stats, code: u8) void {
        stats.counts[code] += 1;
    }

    /// The C's trailing scans (`hist.c:55-61`): the largest code and the
    /// largest count come from one pass over the counted codes afterwards,
    /// not from a tracked maximum per sequence.
    fn finish(stats: *Stats) void {
        for (stats.counts, 0..) |count_of, code| {
            if (count_of != 0) {
                stats.max_code = @intCast(code);
                if (count_of > stats.most_frequent) stats.most_frequent = count_of;
            }
        }
    }
};

/// The three alphabets' histograms in one pass over the sequences: the C
/// stores each sequence's three codes in the store at emit time
/// (`ZSTD_storeSeq`, `zstd_compress.c:2700-2717`); this port computes them
/// once here rather than once per consumer.
fn countStats(source: []const Sequence) [alphabet_count]Stats {
    var stats: [alphabet_count]Stats = @splat(.{});
    for (source) |sequence| {
        const codes = codesOf(sequence);
        stats[@backingInt(Alphabet.literals_lengths)].add(codes.literals_lengths);
        stats[@backingInt(Alphabet.offsets)].add(codes.offsets);
        stats[@backingInt(Alphabet.match_lengths)].add(codes.match_lengths);
    }
    for (&stats) |*stats_one| stats_one.finish();
    return stats;
}

/// Write a sequences section (`§3.1.1.3.2`) for `sequences`, updating `state`
/// with the tables this block resolved. Returns the section's length.
///
/// An empty block's section is the single zero byte ("there are no sequences.
/// The sequence section stops here", `§3.1.1.3.2.1`) and leaves the state
/// alone. Every other block resolves one table per alphabet, in the section's
/// order, and then writes one interleaved bitstream.
pub fn write(
    target: []u8,
    source: []const Sequence,
    state: *State,
    strategy: common.Strategy,
) Error!usize {
    if (source.len == 0) {
        if (target.len < 1) return error.BufferTooSmall;
        target[0] = 0;
        return 1;
    }
    var cursor = try writeSequenceCount(target, source.len);
    const stats = countStats(source);
    var modes: [alphabet_count]sequences.Mode = undefined;
    for (description_order) |alphabet| {
        const index = @backingInt(alphabet);
        modes[index] = selectMode(alphabet, &stats[index], @intCast(source.len), state, strategy);
    }
    // The modes byte: "bits 7-6 Literal_Lengths_Mode, 5-4 Offsets_Mode, 3-2
    // Match_Lengths_Mode, 1-0 Reserved", and "The last field, Reserved, must
    // be all zeroes".
    if (cursor >= target.len) return error.BufferTooSmall;
    const literals_mode: u8 = @backingInt(modes[@backingInt(Alphabet.literals_lengths)]);
    const offsets_mode: u8 = @backingInt(modes[@backingInt(Alphabet.offsets)]);
    const match_mode: u8 = @backingInt(modes[@backingInt(Alphabet.match_lengths)]);
    target[cursor] = (literals_mode << 6) | (offsets_mode << 4) | (match_mode << 2);
    cursor += 1;

    var resolved: std.EnumArray(Alphabet, Resolved) = .initUndefined();
    for (description_order) |alphabet| {
        const index = @backingInt(alphabet);
        cursor += try writeTable(
            target[cursor..],
            alphabet,
            modes[index],
            &stats[index],
            @intCast(source.len),
            state,
            codeOf(alphabet, codesOf(source[source.len - 1])),
        );
        resolved.set(alphabet, state.tables.get(alphabet).?);
    }
    cursor += try writeBitstream(target[cursor..], source, &resolved);
    return cursor;
}

/// `§3.1.1.3.2.1`'s Number_of_Sequences forms: "if (byte0 < 128):
/// Number_of_Sequences = byte0. Uses 1 byte"; "if (byte0 < 255):
/// Number_of_Sequences = ((byte0 - 128) << 8) + byte1. Uses 2 bytes"; "if
/// (byte0 == 255): Number_of_Sequences = byte1 + (byte2 << 8) + 0x7F00. Uses
/// 3 bytes" — `zstd_compress.c:2942-2950`.
fn writeSequenceCount(target: []u8, count: usize) Error!usize {
    assert(count >= 1);
    assert(count <= 0x7f00 + 0xffff);
    if (count < 128) {
        if (target.len < 1) return error.BufferTooSmall;
        target[0] = @intCast(count);
        return 1;
    }
    if (count < 0x7f00) {
        if (target.len < 2) return error.BufferTooSmall;
        target[0] = @intCast((count >> 8) + 0x80);
        target[1] = @truncate(count);
        return 2;
    }
    if (target.len < 3) return error.BufferTooSmall;
    const rest = count - 0x7f00;
    target[0] = 0xff;
    target[1] = @truncate(rest);
    target[2] = @truncate(rest >> 8);
    return 3;
}

/// `kInverseProbabilityLog256` (`zstd_compress_sequences.c:21-47`):
/// `floor(-log2(x / 256) * 256)` for `x` in `[0, 256)`, 0 at 0.
const k_inverse_probability_log256 = [256]u16{
    0,    2048, 1792, 1642, 1536, 1453, 1386, 1329, 1280, 1236, 1197, 1162,
    1130, 1100, 1073, 1047, 1024, 1001, 980,  960,  941,  923,  906,  889,
    874,  859,  844,  830,  817,  804,  791,  779,  768,  756,  745,  734,
    724,  714,  704,  694,  685,  676,  667,  658,  650,  642,  633,  626,
    618,  610,  603,  595,  588,  581,  574,  567,  561,  554,  548,  542,
    535,  529,  523,  517,  512,  506,  500,  495,  489,  484,  478,  473,
    468,  463,  458,  453,  448,  443,  438,  434,  429,  424,  420,  415,
    411,  407,  402,  398,  394,  390,  386,  382,  377,  373,  370,  366,
    362,  358,  354,  350,  347,  343,  339,  336,  332,  329,  325,  322,
    318,  315,  311,  308,  305,  302,  298,  295,  292,  289,  286,  282,
    279,  276,  273,  270,  267,  264,  261,  258,  256,  253,  250,  247,
    244,  241,  239,  236,  233,  230,  228,  225,  222,  220,  217,  215,
    212,  209,  207,  204,  202,  199,  197,  194,  192,  190,  187,  185,
    182,  180,  178,  175,  173,  171,  168,  166,  164,  162,  159,  157,
    155,  153,  151,  149,  146,  144,  142,  140,  138,  136,  134,  132,
    130,  128,  126,  123,  121,  119,  117,  115,  114,  112,  110,  108,
    106,  104,  102,  100,  98,   96,   94,   93,   91,   89,   87,   85,
    83,   82,   80,   78,   76,   74,   73,   71,   69,   67,   66,   64,
    62,   61,   59,   57,   55,   54,   52,   50,   49,   47,   46,   44,
    42,   41,   39,   37,   36,   34,   33,   31,   30,   28,   26,   25,
    23,   22,   20,   19,   17,   16,   14,   13,   11,   10,   8,    7,
    5,    4,    2,    1,
};

/// The Predefined_Mode normalized distribution for an alphabet
/// (`§3.1.1.3.2.2`).
fn defaultDistribution(alphabet: Alphabet) []const i16 {
    return switch (alphabet) {
        .literals_lengths => &sequences.literals_length_distribution,
        .offsets => &sequences.offset_distribution,
        .match_lengths => &sequences.match_length_distribution,
    };
}

/// `ZSTD_crossEntropyCost` (`zstd_compress_sequences.c:105-122`): the
/// default table's estimated bits, from the distribution's norm values.
fn crossEntropyCost(
    norm: []const i16,
    accuracy_log: u5,
    counts: []const u32,
    max_code: u16,
) usize {
    const shift: u5 = @intCast(8 - accuracy_log);
    var cost: u32 = 0;
    for (0..@as(usize, max_code) + 1) |symbol| {
        const norm_acc: u32 = if (norm[symbol] != -1) @intCast(norm[symbol]) else 1;
        const norm256: u32 = norm_acc << shift;
        assert(norm256 > 0);
        assert(norm256 < 256);
        cost += counts[symbol] * k_inverse_probability_log256[norm256];
    }
    return cost >> 8;
}

/// `ZSTD_entropyCost` (`zstd_compress_sequences.c:71-88`): the entropy
/// bound of the distribution itself, on the 256-scale inverse probability
/// table.
fn entropyCost(counts: []const u32, max_code: u16, total: u32) usize {
    assert(total > 0);
    var cost: u32 = 0;
    for (0..@as(usize, max_code) + 1) |symbol| {
        const count = counts[symbol];
        var norm: u32 = (256 * count) / total;
        if (count != 0 and norm == 0) norm = 1;
        cost += count * k_inverse_probability_log256[norm];
    }
    return cost >> 8;
}

/// `ZSTD_fseBitCost` (`zstd_compress_sequences.c:92-119`): the estimated
/// bits of encoding the distribution with an existing table, or null when
/// the table cannot represent every symbol the distribution uses.
fn fseBitCost(
    table: *const fse_compress.Table,
    counts: []const u32,
    max_code: u16,
) ?usize {
    const accuracy_log: u5 = 8;
    if (table.maxSymbol() < max_code) return null;
    const table_log: u32 = table.norm.accuracy_log;
    const bad_cost = (table_log + 1) << accuracy_log;
    var cost: u64 = 0;
    for (0..@as(usize, max_code) + 1) |symbol| {
        if (counts[symbol] == 0) continue;
        const bit_cost = table.bitCost(@intCast(symbol), accuracy_log);
        if (bit_cost >= bad_cost) return null;
        cost += @as(u64, counts[symbol]) * bit_cost;
    }
    return @intCast(cost >> accuracy_log);
}

/// `ZSTD_NCountCost` (`zstd_compress_sequences.c:59-68`): the table
/// description's byte length for the distribution, normalized at the
/// optimal accuracy log.
fn nCountCost(
    alphabet: Alphabet,
    stats: *const Stats,
    sequence_count: u32,
) ?usize {
    const spec = specOf(alphabet);
    const accuracy_log = fse_compress.optimalAccuracyLog(
        spec.accuracy_log_max,
        sequence_count,
        stats.max_code,
        2,
    );
    var norm: fse_compress.Norm = undefined;
    fse_compress.normalize(
        &norm,
        &stats.counts,
        sequence_count,
        stats.max_code,
        accuracy_log,
        if (sequence_count >= 2048) .minus_one else .one,
    ) catch return null;
    var scratch: [512]u8 = undefined;
    return fse_compress.writeDescription(&scratch, &norm) catch return null;
}

/// The table a repeat-cost estimate reads: the previous block's resolved
/// table, `null` when it cannot be a repeat source (RLE has no FSE table).
fn repeatTableFrom(
    tables: *const std.EnumArray(Alphabet, ?Resolved),
    alphabet: Alphabet,
) ?*const fse_compress.Table {
    const resolved = tables.get(alphabet) orelse return null;
    return switch (resolved) {
        .fse => |table| table,
        .predefined => &predefined_tables[@backingInt(alphabet)],
        .rle => null,
    };
}

/// The C's mode ladder (`ZSTD_selectEncodingType`,
/// `zstd_compress_sequences.c:157-235`): the fast heuristic for
/// `strategy < ZSTD_lazy` (fast, dfast, greedy), and the integer bit-cost
/// comparison for lazy and above.
///
/// Fast path, with `mult = 10 - strategy`: one code carries every sequence
/// chooses RLE (Predefined at two or fewer sequences); a `valid` previous
/// table and fewer than 1000 sequences chooses Repeat; below
/// `dynamicFse_nbSeq_min` or a skewed distribution chooses Predefined;
/// otherwise FSE_Compressed.
///
/// Cost path: compare the default table's cross-entropy cost, the previous
/// table's FSE bit cost, and the compressed table's description cost plus
/// the entropy bound, in that order of ties.
fn selectMode(
    alphabet: Alphabet,
    stats: *const Stats,
    sequence_count: u32,
    state: *State,
    strategy: common.Strategy,
) sequences.Mode {
    return selectModeWith(
        alphabet,
        stats,
        sequence_count,
        &state.repeat,
        &state.tables,
        strategy,
    );
}

/// The mode ladder over explicit repeat-mode and resolved-table views, so
/// the post-sequence block splitter's estimator can run it without touching
/// the frame's state.
fn selectModeWith(
    alphabet: Alphabet,
    stats: *const Stats,
    sequence_count: u32,
    repeat: *std.EnumArray(Alphabet, Repeat),
    tables: *const std.EnumArray(Alphabet, ?Resolved),
    strategy: common.Strategy,
) sequences.Mode {
    const spec = specOf(alphabet);
    // Predefined_Mode is not allowed for the offset alphabet once a code
    // above the default distribution's range appears
    // (`zstd_compress_sequences.c:2822`: `max <= DefaultMaxOff`).
    const default_allowed = stats.max_code <= spec.default_symbol_max;
    if (stats.most_frequent == sequence_count) {
        repeat.set(alphabet, .none);
        if (default_allowed and sequence_count <= 2) return .predefined;
        return .rle;
    }
    if (@backingInt(strategy) < @backingInt(common.Strategy.lazy)) {
        if (default_allowed) {
            if (repeat.get(alphabet) == .valid and sequence_count < 1000) return .repeat;
            const mult: u32 = 10 - @as(u32, @backingInt(strategy));
            const dynamic_min = ((@as(u32, 1) << spec.accuracy_log_default) * mult) >> 3;
            if (sequence_count < dynamic_min or
                stats.most_frequent < (sequence_count >> (spec.accuracy_log_default - 1)))
            {
                repeat.set(alphabet, .none);
                return .predefined;
            }
        }
        repeat.set(alphabet, .check);
        return .fse;
    }
    const basic_cost: ?usize = if (default_allowed)
        crossEntropyCost(
            defaultDistribution(alphabet),
            spec.accuracy_log_default,
            &stats.counts,
            stats.max_code,
        )
    else
        null;
    const repeat_cost: ?usize = if (repeat.get(alphabet) != .none)
        if (repeatTableFrom(tables, alphabet)) |table|
            fseBitCost(table, &stats.counts, stats.max_code)
        else
            null
    else
        null;
    const compressed_cost: usize = if (nCountCost(alphabet, stats, sequence_count)) |ncount|
        (ncount << 3) + entropyCost(&stats.counts, stats.max_code, sequence_count)
    else
        std.math.maxInt(usize);
    if (basic_cost) |basic| {
        const repeat_ok = if (repeat_cost) |repeat_cost_one|
            basic <= repeat_cost_one
        else
            true;
        if (repeat_ok and basic <= compressed_cost) {
            repeat.set(alphabet, .none);
            return .predefined;
        }
    }
    if (repeat_cost) |repeat_cost_one| {
        if (repeat_cost_one <= compressed_cost) return .repeat;
    }
    repeat.set(alphabet, .check);
    return .fse;
}

/// Resolve one alphabet's table for this block and write its description
/// (`§3.1.1.3.2.1`'s four Compression_Modes): nothing for Predefined, the
/// symbol byte for RLE, and the `§4.1.1` description for FSE_Compressed.
/// Returns the bytes written.
fn writeTable(
    target: []u8,
    alphabet: Alphabet,
    mode: sequences.Mode,
    stats: *const Stats,
    sequence_count: u32,
    state: *State,
    last_code: u8,
) Error!usize {
    const spec = specOf(alphabet);
    switch (mode) {
        .predefined => {
            state.tables.set(alphabet, .predefined);
            return 0;
        },
        .rle => {
            if (target.len < 1) return error.BufferTooSmall;
            target[0] = @intCast(stats.max_code);
            state.tables.set(alphabet, .{ .rle = @intCast(stats.max_code) });
            return 1;
        },
        .repeat => {
            // No bytes: the decoder reuses its previous table
            // (`§3.1.1.3.2.1`), and this writer keeps the matching one.
            assert(state.tables.get(alphabet) != null);
            return 0;
        },
        .fse => {
            // `selectMode` already set the C's `*repeatMode = FSE_repeat_check`.
            const accuracy_log = fse_compress.optimalAccuracyLog(
                spec.accuracy_log_max,
                sequence_count,
                stats.max_code,
                2,
            );
            var norm: fse_compress.Norm = undefined;
            // The C's last-symbol step (`zstd_compress_sequences.c:271-278`):
            // the last sequence's code is excluded from the distribution
            // when it appears more than once, and the low-probability
            // decision follows the decremented count (`ZSTD_useLowProbCount`
            // is evaluated on `nbSeq_1`, not `nbSeq`). The accuracy log stays
            // the one `FSE_optimalTableLog` chose for the full count.
            var counts = stats.counts;
            var count_1 = sequence_count;
            if (counts[last_code] > 1) {
                counts[last_code] -= 1;
                count_1 -= 1;
            }
            try fse_compress.normalize(
                &norm,
                &counts,
                count_1,
                stats.max_code,
                accuracy_log,
                if (count_1 >= 2048) .minus_one else .one,
            );
            const written = try fse_compress.writeDescription(target, &norm);
            // Build into the alphabet's inactive slot, then publish: an
            // abandoned block's build lands where no live table resolves,
            // so the block layer's revert is the header alone.
            const slot = 1 - state.active.get(alphabet);
            state.built.getPtr(alphabet)[slot] = fse_compress.buildTable(norm);
            state.active.set(alphabet, slot);
            state.tables.set(alphabet, .{ .fse = &state.built.getPtr(alphabet)[slot] });
            return written;
        },
    }
}

/// Write the interleaved bitstream (`ZSTD_encodeSequences_body`,
/// `zstd_compress_sequences.c:291-382`), the exact inverse of
/// `sequences.decode`'s walk:
///
/// 1. the three states initialize from the LAST sequence's codes;
/// 2. that sequence's extra bits go in first, at the stream's low end (the
///    decoder reads them last);
/// 3. then sequences `nbSeq-2 .. 0` write their transition bits in OF, ML,
///    LL order and their extra bits in LL, ML, OF order;
/// 4. the states flush ML, OF, LL — the order the decoder's initial-state
///    reads are reversed from — and the stream closes with its 1 bit.
fn writeBitstream(
    target: []u8,
    source: []const Sequence,
    resolved: *const std.EnumArray(Alphabet, Resolved),
) Error!usize {
    // The register-resident accumulator, for the same reason the Huffman
    // streams use it: six fields per sequence through a memory-resident
    // writer would pay a store-load round trip per field.
    var accumulator: bits.BackwardAccumulator = .init;
    var written: usize = 0;
    var states: [alphabet_count]u16 = undefined;
    const last = source.len - 1;
    {
        // An RLE alphabet's cell reads zero bits and never moves: it carries
        // no state at all.
        const last_codes = codesOf(source[last]);
        for (description_order) |alphabet| {
            const index = @backingInt(alphabet);
            const table = machineOf(resolved.get(alphabet), alphabet) orelse continue;
            states[index] = table.initState(codeOf(alphabet, last_codes));
        }
        try writeExtras(&accumulator, target, &written, source[last], last_codes);
    }
    var index = last;
    while (index > 0) {
        index -= 1;
        // "FSE_encodeSymbol(&stateOffsetBits, ofCode)" and the two that
        // follow: the transition bits, in the reverse of the decoder's
        // update order. A fixed two-flush schedule per sequence: the three
        // transitions (at most 9 + 8 + 9 bits — the alphabets' accuracy
        // logs) and the literals-length extra (at most 16) total 42 under
        // any flush residue; the match-length and offset extras (at most 16
        // and 31) take the second flush. The per-field fit checks — six
        // data-dependent branches per sequence — become two predictable
        // bounds branches.
        const codes = codesOf(source[index]);
        const transition_order = [alphabet_count]Alphabet{
            .offsets,
            .match_lengths,
            .literals_lengths,
        };
        try accumulator.flush(target, &written);
        inline for (transition_order) |alphabet| {
            const state_index = @backingInt(alphabet);
            const code = codeOf(alphabet, codes);
            switch (resolved.get(alphabet)) {
                .rle => |symbol| assert(code == symbol),
                else => |rest| {
                    const table = machineOf(rest, alphabet).?;
                    const transition = table.step(states[state_index], code);
                    accumulator.addUnchecked(transition.bits, transition.bit_count);
                    states[state_index] = transition.state;
                },
            }
        }
        accumulator.addUnchecked(
            source[index].literals_length,
            sequences.literals_length_codes[codes.literals_lengths].extra_bits,
        );
        try accumulator.flush(target, &written);
        accumulator.addUnchecked(
            source[index].match_length - min_match_length,
            sequences.match_length_codes[codes.match_lengths].extra_bits,
        );
        accumulator.addUnchecked(source[index].offset_value, codes.offsets);
    }
    // `FSE_flushCState` in the C's order: ML, OF, LL.
    for (flush_order) |alphabet| {
        const flush_index = @backingInt(alphabet);
        if (machineOf(resolved.get(alphabet), alphabet)) |table| {
            try accumulator.add(target, &written, states[flush_index], table.norm.accuracy_log);
        }
    }
    return accumulator.close(target, &written);
}

/// The sequence's raw extra bits (`§3.1.1.3.2.1.1`): each value's low
/// Number_of_Bits bits, in LL, ML, OF order — the reverse of the decoder's
/// read order, which takes offset first. `codes` are the caller's: one
/// `codesOf` per sequence serves the transitions and the extras both.
fn writeExtras(
    accumulator: *bits.BackwardAccumulator,
    target: []u8,
    written: *usize,
    sequence: Sequence,
    codes: Codes,
) error{BufferTooSmall}!void {
    try accumulator.add(
        target,
        written,
        sequence.literals_length,
        sequences.literals_length_codes[codes.literals_lengths].extra_bits,
    );
    try accumulator.add(
        target,
        written,
        sequence.match_length - min_match_length,
        sequences.match_length_codes[codes.match_lengths].extra_bits,
    );
    try accumulator.add(
        target,
        written,
        sequence.offset_value,
        codes.offsets,
    );
}

/// The code an alphabet's symbol takes, from the sequence's codes.
fn codeOf(alphabet: Alphabet, codes: Codes) u8 {
    return switch (alphabet) {
        .literals_lengths => codes.literals_lengths,
        .offsets => codes.offsets,
        .match_lengths => codes.match_lengths,
    };
}

/// The index of the highest set bit; `value` must be nonzero.
fn highBit(value: u32) u5 {
    assert(value != 0);
    return @intCast(31 - @clz(value));
}

/// `FSE_bitCost` (`fse.h:485-500`) from a normalized distribution without
/// building the full encode table: the per-symbol bit cost depends only on
/// that symbol's transform delta (`FSE_buildCTable_wksp`,
/// `fse_compress.c:176-215`).
fn bitCostFromNorm(norm: *const fse_compress.Norm, symbol: u8, accuracy_log: u5) u32 {
    assert(symbol < norm.symbol_count);
    const log: u32 = norm.accuracy_log;
    const table_size: u32 = @as(u32, 1) << @intCast(log);
    const count = norm.counts[symbol];
    const delta: u32 = if (count == 0)
        ((log + 1) << 16) -% table_size
    else if (count == -1 or count == 1)
        (log << 16) -% table_size
    else blk: {
        const count_u: u32 = @intCast(count);
        const max_bits_out: u32 = log - @as(u32, highBit(count_u - 1));
        const min_state_plus: u32 = count_u << @intCast(max_bits_out);
        break :blk (max_bits_out << 16) -% min_state_plus;
    };
    const min_nb_bits: u32 = delta >> 16;
    const threshold: u32 = (min_nb_bits + 1) << 16;
    const delta_from_threshold: u32 = threshold -% (delta +% table_size);
    const normalized_delta: u32 = (delta_from_threshold << accuracy_log) >> @intCast(log);
    const bit_multiplier: u32 = @as(u32, 1) << accuracy_log;
    return (min_nb_bits + 1) * bit_multiplier - normalized_delta;
}

/// `ZSTD_fseBitCost` over a normalized distribution (`zstd_compress_sequences.c:92-119`),
/// matching the exact formula on a built table to the bit.
fn fseBitCostNorm(
    norm: *const fse_compress.Norm,
    counts: []const u32,
    max_code: u16,
) ?usize {
    const accuracy_log: u5 = 8;
    if (norm.symbol_count - 1 < max_code) return null;
    const bad_cost = (@as(u32, norm.accuracy_log) + 1) << accuracy_log;
    var cost: u64 = 0;
    for (0..@as(usize, max_code) + 1) |symbol| {
        if (counts[symbol] == 0) continue;
        const bit_cost = bitCostFromNorm(norm, @intCast(symbol), accuracy_log);
        if (bit_cost >= bad_cost) return null;
        cost += @as(u64, counts[symbol]) * bit_cost;
    }
    return @intCast(cost >> accuracy_log);
}

/// The additional bits the sequence codes carry in the bitstream
/// (`ZSTD_estimateBlockSize_symbolType`'s loop over the code table).
fn symbolExtraBits(alphabet: Alphabet, stats: *const Stats) usize {
    var total: usize = 0;
    for (0..@as(usize, stats.max_code) + 1) |symbol| {
        const count = stats.counts[symbol];
        if (count == 0) continue;
        const extra: usize = switch (alphabet) {
            .literals_lengths => sequences.literals_length_codes[symbol].extra_bits,
            .offsets => symbol,
            .match_lengths => sequences.match_length_codes[symbol].extra_bits,
        };
        total += @as(usize, count) * extra;
    }
    return total;
}

/// `ZSTD_estimateBlockSize_symbolType` (`zstd_compress.c:3862-3897`) for one
/// alphabet over a chunk: the mode's coded bits plus the extra bits, in
/// whole bytes; a repeat/compressed table that cannot cover the chunk's
/// codes returns the C's `nbSeq * 10` fallback.
fn symbolTypeEstimate(
    alphabet: Alphabet,
    mode: sequences.Mode,
    stats: *const Stats,
    sequence_count: usize,
    table: ?*const fse_compress.Table,
    norm: ?*const fse_compress.Norm,
) usize {
    const spec = specOf(alphabet);
    var cost_bits: usize = switch (mode) {
        .predefined => crossEntropyCost(
            defaultDistribution(alphabet),
            spec.accuracy_log_default,
            &stats.counts,
            stats.max_code,
        ),
        .rle => 0,
        .repeat => fseBitCost(table.?, &stats.counts, stats.max_code) orelse
            return sequence_count * 10,
        .fse => fseBitCostNorm(norm.?, &stats.counts, stats.max_code) orelse
            return sequence_count * 10,
    };
    cost_bits += symbolExtraBits(alphabet, stats);
    return cost_bits >> 3;
}

/// `ZSTD_buildBlockEntropyStats_sequences` + `ZSTD_estimateBlockSize_sequences`
/// (`zstd_compress.c:3753-3796,3900-3928`): the post-sequence block
/// splitter's sequences-section size estimate for a chunk of sequences,
/// without touching the frame's state. Returns `null` when the C's table
/// build would fail (the split helper then stops without splitting there).
pub fn estimateBlockSize(
    source: []const Sequence,
    state: *const State,
    strategy: common.Strategy,
) ?usize {
    const n = source.len;
    assert(n > 0);
    const stats_all = countStats(source);
    var repeat = state.repeat;
    const last_codes = codesOf(source[n - 1]);
    var desc_total: usize = 0;
    var symbol_total: usize = 0;
    var norms: [alphabet_count]fse_compress.Norm = undefined;
    for (description_order) |alphabet| {
        const index = @backingInt(alphabet);
        const stats = &stats_all[index];
        const mode = selectModeWith(
            alphabet,
            stats,
            @intCast(n),
            &repeat,
            &state.tables,
            strategy,
        );
        var desc_len: usize = 0;
        var table: ?*const fse_compress.Table = null;
        var norm: ?*const fse_compress.Norm = null;
        switch (mode) {
            .predefined => {},
            .rle => desc_len = 1,
            .repeat => {
                table = repeatTableFrom(&state.tables, alphabet) orelse return null;
            },
            .fse => {
                const spec = specOf(alphabet);
                const accuracy_log = fse_compress.optimalAccuracyLog(
                    spec.accuracy_log_max,
                    @intCast(n),
                    stats.max_code,
                    2,
                );
                var counts = stats.counts;
                var count_1: u32 = @intCast(n);
                const last_code = codeOf(alphabet, last_codes);
                if (counts[last_code] > 1) {
                    counts[last_code] -= 1;
                    count_1 -= 1;
                }
                fse_compress.normalize(
                    &norms[index],
                    &counts,
                    count_1,
                    stats.max_code,
                    accuracy_log,
                    if (count_1 >= 2048) .minus_one else .one,
                ) catch return null;
                var scratch: [512]u8 = undefined;
                desc_len = fse_compress.writeDescription(
                    &scratch,
                    &norms[index],
                ) catch return null;
                norm = &norms[index];
            },
        }
        desc_total += desc_len;
        symbol_total += symbolTypeEstimate(alphabet, mode, stats, n, table, norm);
    }
    const header_size: usize = 1 + 1 +
        @as(usize, @intFromBool(n >= 128)) +
        @as(usize, @intFromBool(n >= 0x7f00));
    return symbol_total + desc_total + header_size;
}

// ---------------------------------------------------------------------------
// Tests. Spec: docs/specs/rfc8878-zstd.txt §3.1.1.3.2 (the section),
// §3.1.1.3.2.1 (the header and the modes), §3.1.1.3.2.1.1 (Tables 16/17),
// §3.1.1.3.2.1.2 (the bitstream), §3.1.1.3.2.2 (the default distributions),
// §3.1.1.4 (sequence execution). Every round trip runs the landed decoder
// over the writer's bytes.
// ---------------------------------------------------------------------------

test "the estimator's norm bit cost matches a built FSE table" {
    // The splitter's sequences estimate computes `FSE_bitCost` straight from
    // a normalized distribution (`bitCostFromNorm`) instead of building the
    // full encode table; the shortcut must agree with the table to the bit.
    const cases = [_]struct { max_symbol: u16, total: u32, weight: u16 }{
        .{ .max_symbol = 5, .total = 40, .weight = 3 },
        .{ .max_symbol = 35, .total = 300, .weight = 7 },
        .{ .max_symbol = 52, .total = 2048, .weight = 13 },
        .{ .max_symbol = 31, .total = 150, .weight = 5 },
    };
    for (cases) |case| {
        var counts: [256]u32 = @splat(0);
        for (0..@as(usize, case.max_symbol) + 1) |symbol| {
            counts[symbol] = case.weight + @as(u32, @intCast(symbol % 5)) + 1;
        }
        var total: u32 = 0;
        for (counts[0 .. @as(usize, case.max_symbol) + 1]) |count| total += count;
        for ([_]fse_compress.LowProbability{ .one, .minus_one }) |low| {
            const accuracy_log = fse_compress.optimalAccuracyLog(
                9,
                total,
                case.max_symbol,
                2,
            );
            var norm: fse_compress.Norm = undefined;
            try fse_compress.normalize(
                &norm,
                &counts,
                total,
                case.max_symbol,
                accuracy_log,
                low,
            );
            const table = fse_compress.buildTable(norm);
            for (0..@as(usize, case.max_symbol) + 1) |symbol| {
                try testing.expectEqual(
                    table.bitCost(@intCast(symbol), 8),
                    bitCostFromNorm(&norm, @intCast(symbol), 8),
                );
            }
        }
    }
}

test "the code tables are Tables 16 and 17" {
    // RFC 8878 §3.1.1.3.2.1.1 — "Literals length codes are values ranging
    // from 0 to 35 ... They define lengths from 0 to 131071 bytes"; match
    // length codes 0-52 define 3 to 131074. The C's `LL_Code`/`ML_Code`
    // shortcut (`highbit + delta`) must agree with the band tables for every
    // value either can name.
    for (0..64) |value| {
        try testing.expectEqual(
            bandOf(&sequences.literals_length_codes, @intCast(value)),
            literalsLengthCode(@intCast(value)),
        );
    }
    for (64..131072) |value| {
        try testing.expectEqual(
            bandOf(&sequences.literals_length_codes, @intCast(value)),
            literalsLengthCode(@intCast(value)),
        );
    }
    for (3..131) |value| {
        try testing.expectEqual(
            bandOf(&sequences.match_length_codes, @intCast(value)),
            matchLengthCode(@intCast(value)),
        );
    }
    for (131..131075) |value| {
        try testing.expectEqual(
            bandOf(&sequences.match_length_codes, @intCast(value)),
            matchLengthCode(@intCast(value)),
        );
    }
    // The offset code is the value's highest bit: `Offset_Value =
    // (1 << offsetCode) + readNBits(offsetCode)`.
    for (1..4096) |value| {
        try testing.expectEqual(
            bandOf(&sequences.offset_codes, @intCast(value)),
            offsetCode(@intCast(value)),
        );
    }
}

test "writeSequenceCount covers the three forms' boundaries" {
    // RFC 8878 §3.1.1.3.2.1 — 127 is the last 1-byte count, 128 the first
    // 2-byte one, 0x7f00 the first 3-byte one, and the decoder's own reader
    // must recover each.
    var target: [4]u8 = undefined;
    try testing.expectEqual(@as(usize, 1), try writeSequenceCount(&target, 127));
    try testing.expectEqualSlices(u8, &.{0x7f}, target[0..1]);
    try testing.expectEqual(@as(usize, 2), try writeSequenceCount(&target, 128));
    try testing.expectEqualSlices(u8, &.{ 0x80, 0x80 }, target[0..2]);
    try testing.expectEqual(@as(usize, 2), try writeSequenceCount(&target, 0x7eff));
    try testing.expectEqual(@as(usize, 3), try writeSequenceCount(&target, 0x7f00));
    try testing.expectEqualSlices(u8, &.{ 0xff, 0x00, 0x00 }, target[0..3]);
    for ([_]usize{ 1, 127, 128, 255, 0x7eff, 0x7f00, 0x7f00 + 0xffff }) |count| {
        const len = try writeSequenceCount(&target, count);
        // A nonzero count is followed by the modes byte, which the reader
        // needs to parse the header at all.
        target[len] = 0;
        const header = try sequences.parseHeader(target[0 .. len + 1]);
        try testing.expectEqual(@as(u32, @intCast(count)), header.sequence_count);
    }
}

test "a zero-sequence section is the single zero byte" {
    // RFC 8878 §3.1.1.3.2.1 — "there are no sequences. The sequence section
    // stops here", and the C writes the 1-byte form. The state is
    // untouched: "The FSE tables used in Repeat_Mode are not updated."
    var target: [8]u8 = undefined;
    var state: State = .empty;
    const written = try write(&target, &.{}, &state, .fast);
    try testing.expectEqual(@as(usize, 1), written);
    try testing.expectEqualSlices(u8, &.{0x00}, target[0..1]);
    try testing.expect(state.tables.get(.literals_lengths) == null);
}

test "the writer's sections decode back through the landed decoder" {
    // RFC 8878 §3.1.1.3.2 — the round-trip gate: a section our writer
    // produces, decoded by `sequences.decode`, executes to the same bytes the
    // sequences describe. The shapes sweep every mode: a handful of sequences
    // (Predefined), one code repeated (RLE), a skewed long block (FSE), and
    // every offset form (Table 18's rules are the decoder's).
    var rng: DefaultPrng = .init(0x5E9);
    const random = rng.random();
    var source: [512]Sequence = undefined;
    for (0..200) |_| {
        const count = random.uintLessThan(usize, 40) + 1;
        // A real encoder only emits offsets its own output makes addressable
        // (`§3.1.1.4`): the offset never reaches past what the block has
        // produced, literals included.
        var produced: u32 = 0;
        for (source[0..count]) |*sequence| {
            const literals_length = random.uintLessThan(u32, 200);
            const match_length = random.uintLessThan(u32, 300) + min_match_length;
            const span = produced + literals_length;
            const offset = if (span == 0) 1 else random.uintLessThan(u32, @min(span, 4096)) + 1;
            sequence.* = .{
                .literals_length = literals_length,
                .match_length = match_length,
                .offset_value = offset + 3,
            };
            produced = span + match_length;
        }
        var target: [16384]u8 = undefined;
        var state: State = .empty;
        const written = try write(&target, source[0..count], &state, .fast);
        // The decoder's own run, over a literals buffer with enough bytes.
        var literals_source: [16384]u8 = undefined;
        var literals_len: usize = 0;
        for (source[0..count]) |sequence| {
            for (0..sequence.literals_length) |_| {
                literals_source[literals_len] = @truncate(literals_len);
                literals_len += 1;
            }
        }
        var decoded: [64 * 1024]u8 = undefined;
        var decode_state: sequences.State = .empty;
        const section = try sequences.decode(
            target[0..written],
            literals_source[0..literals_len],
            &decoded,
            0,
            &.{},
            0,
            &decode_state,
        );
        // Sequence Execution's own accounting: every literals byte is copied
        // exactly once, in order, and every match repeats the bytes at its
        // offset — the decoder's output is the check.
        var expected: [64 * 1024]u8 = undefined;
        var expected_len: usize = 0;
        var literals_consumed: usize = 0;
        for (source[0..count]) |sequence| {
            fastmem.copy(
                u8,
                expected[expected_len..][0..sequence.literals_length],
                literals_source[literals_consumed..][0..sequence.literals_length],
            );
            expected_len += sequence.literals_length;
            literals_consumed += sequence.literals_length;
            const offset = sequence.offset_value - 3;
            for (0..sequence.match_length) |index| {
                expected[expected_len + index] = expected[expected_len + index - offset];
            }
            expected_len += sequence.match_length;
        }
        // The trailing literals ("these bytes are added at the end of the
        // block") are part of the decoder's output too.
        const trailing = literals_len - literals_consumed;
        fastmem.copy(
            u8,
            expected[expected_len..][0..trailing],
            literals_source[literals_consumed..][0..trailing],
        );
        expected_len += trailing;
        try testing.expectEqual(expected_len, section.bytes_written);
        try testing.expectEqualSlices(u8, expected[0..expected_len], decoded[0..expected_len]);
    }
}

test "the mode ladder follows the C's thresholds" {
    // RFC 8878 §3.1.1.3.2.1 (Table 15) — the fast strategy's ladder
    // (`ZSTD_selectEncodingType`, `zstd_compress_sequences.c:157-235`):
    // Predefined over RLE at two or fewer sequences, RLE when one code
    // carries all, Predefined below 72 (lengths) / 36 (offsets) sequences or
    // when `mostFrequent < nbSeq >> (defaultNormLog - 1)`, FSE above.
    var state: State = .empty;
    var stats: Stats = .{};
    // One code carrying all 40 sequences, with another code present: RLE.
    stats.counts[3] = 40;
    stats.counts[5] = 1;
    stats.max_code = 5;
    stats.most_frequent = 40;
    try testing.expectEqual(
        sequences.Mode.rle,
        selectMode(.literals_lengths, &stats, 40, &state, .fast),
    );
    // The same shape at two sequences: Predefined, "since RLE uses 1 byte,
    // but set_basic uses 5-6 bits per symbol").
    try testing.expectEqual(
        sequences.Mode.predefined,
        selectMode(.literals_lengths, &stats, 2, &state, .fast),
    );
    // A spread distribution under the threshold: Predefined.
    stats = .{};
    stats.counts[1] = 20;
    stats.counts[2] = 20;
    stats.max_code = 2;
    stats.most_frequent = 20;
    try testing.expectEqual(
        sequences.Mode.predefined,
        selectMode(.literals_lengths, &stats, 40, &state, .fast),
    );
    // A flat distribution over the threshold: Predefined too
    // (`mostFrequent < nbSeq >> (defaultNormLog - 1)`, 100 >> 5 = 3).
    stats = .{};
    stats.counts[1] = 2;
    stats.counts[2] = 2;
    stats.max_code = 30;
    stats.most_frequent = 2;
    try testing.expectEqual(
        sequences.Mode.predefined,
        selectMode(.literals_lengths, &stats, 100, &state, .fast),
    );
    // A distribution with a dominant code over the threshold: FSE_Compressed.
    stats = .{};
    stats.counts[1] = 50;
    stats.counts[2] = 50;
    stats.max_code = 2;
    stats.most_frequent = 50;
    try testing.expectEqual(
        sequences.Mode.fse,
        selectMode(.literals_lengths, &stats, 100, &state, .fast),
    );
    // The offset alphabet's default distribution stops at code 28: a larger
    // code disallows Predefined, whatever the counts.
    stats.max_code = 29;
    try testing.expectEqual(
        sequences.Mode.fse,
        selectMode(.offsets, &stats, 100, &state, .fast),
    );
    try testing.expectEqual(
        sequences.Mode.fse,
        selectMode(.offsets, &stats, 10, &state, .fast),
    );
    // A valid previous table and under 1000 sequences: Repeat (the C's
    // `FSE_repeat_valid`, which only a dictionary sets).
    state.repeat.set(.literals_lengths, .valid);
    stats.max_code = 2;
    try testing.expectEqual(
        sequences.Mode.repeat,
        selectMode(.literals_lengths, &stats, 100, &state, .fast),
    );
    // At 1000 sequences the ladder skips Repeat.
    try testing.expectEqual(
        sequences.Mode.fse,
        selectMode(.literals_lengths, &stats, 1000, &state, .fast),
    );
    // dfast's `mult` is 8, not fast's 9 (`zstd_compress_sequences.c:182`): the
    // length threshold is 64 instead of 72, and the offset threshold 32
    // instead of 36. A 70-sequence dominant length distribution is Predefined
    // at fast and FSE at dfast; a 34-sequence offset distribution the same.
    var fresh: State = .empty;
    stats = .{};
    stats.counts[1] = 35;
    stats.counts[2] = 35;
    stats.max_code = 2;
    stats.most_frequent = 35;
    try testing.expectEqual(
        sequences.Mode.predefined,
        selectMode(.literals_lengths, &stats, 70, &fresh, .fast),
    );
    try testing.expectEqual(
        sequences.Mode.fse,
        selectMode(.literals_lengths, &stats, 70, &fresh, .dfast),
    );
    stats.counts[1] = 17;
    stats.counts[2] = 17;
    stats.most_frequent = 17;
    try testing.expectEqual(
        sequences.Mode.predefined,
        selectMode(.offsets, &stats, 34, &fresh, .fast),
    );
    try testing.expectEqual(
        sequences.Mode.fse,
        selectMode(.offsets, &stats, 34, &fresh, .dfast),
    );
}

test "Repeat_Mode's section carries no table and reuses the previous one" {
    // RFC 8878 §3.1.1.3.2.1 — "The table used in the previous
    // Compressed_Block with Number_Of_Sequences > 0 will be used again ...
    // If this mode is used without any previous sequence table in the frame
    // ... to repeat, this should be treated as corruption." The writer only
    // selects it behind the C's `FSE_repeat_valid`, so these two blocks are
    // the shape a dictionary-loaded table would take: the first resolves real
    // tables, the second carries the Repeat byte and no table bytes, and its
    // codes are a subset of the first block's (what a valid table means).
    var first: [64]Sequence = undefined;
    for (&first, 0..) |*sequence, index| {
        sequence.* = .{
            // Every offset is addressable: the literals alone cover it
            // (`§3.1.1.4`).
            .literals_length = @intCast(40 + index),
            .match_length = @intCast(20 + index),
            .offset_value = @intCast(30 + index + 3),
        };
    }
    var second: [32]Sequence = undefined;
    for (&second, 0..) |*sequence, index| {
        sequence.* = first[index];
    }
    var target: [4096]u8 = undefined;
    var state: State = .empty;
    const first_len = try write(&target, &first, &state, .fast);
    // The tables the first block resolved are now the frame's.
    for (description_order) |alphabet| {
        try testing.expect(state.tables.get(alphabet) != null);
        state.repeat.set(alphabet, .valid);
    }
    var second_target: [4096]u8 = undefined;
    const second_len = try write(&second_target, &second, &state, .fast);
    // The modes byte is all three Repeat, and no table bytes follow it: the
    // count is 1 byte, the modes byte the second, and the bitstream starts
    // right after.
    try testing.expectEqual(@as(u8, 0xfc), second_target[1]);
    const header = try sequences.parseHeader(second_target[0..second_len]);
    try testing.expectEqual(sequences.Mode.repeat, header.modes.?.literals_lengths);
    try testing.expectEqual(sequences.Mode.repeat, header.modes.?.offsets);
    try testing.expectEqual(sequences.Mode.repeat, header.modes.?.match_lengths);
    // And the decoder runs both blocks with the same tables.
    var literals_source: [8192]u8 = undefined;
    var literals_len: usize = 0;
    for (first) |sequence| {
        for (0..sequence.literals_length) |_| {
            literals_source[literals_len] = @truncate(literals_len);
            literals_len += 1;
        }
    }
    var decoded: [64 * 1024]u8 = undefined;
    var decode_state: sequences.State = .empty;
    const first_section = try sequences.decode(
        target[0..first_len],
        literals_source[0..literals_len],
        &decoded,
        0,
        &.{},
        0,
        &decode_state,
    );
    const second_section = try sequences.decode(
        second_target[0..second_len],
        literals_source[0..literals_len],
        &decoded,
        first_section.bytes_written,
        &.{},
        0,
        &decode_state,
    );
    // The second block's output is its own sequences' execution, and the
    // decoder accepted the Repeat section whole.
    try testing.expect(second_section.bytes_written > 0);
    try testing.expectEqual(second_len, second_section.bytes_consumed);
}

/// One decoded section's sequences, read back out of the section by walking
/// the tables the decoder itself resolved.
const DecodedSequences = struct {
    sequences: [512]Sequence = undefined,
    count: usize = 0,
};

/// Walk a Predefined_Mode section with the decoder's own tables and recover
/// each sequence's values: the fixture's three alphabets carry no table bytes
/// and use the `§3.1.1.3.2.2` distributions, so the tables are the public
/// comptime ones.
fn decodePredefinedSequences(section: []const u8) !DecodedSequences {
    var result: DecodedSequences = .{};
    const header = try sequences.parseHeader(section);
    try testing.expectEqual(sequences.Mode.predefined, header.modes.?.literals_lengths);
    try testing.expectEqual(sequences.Mode.predefined, header.modes.?.offsets);
    try testing.expectEqual(sequences.Mode.predefined, header.modes.?.match_lengths);
    const tables = [alphabet_count]fse.Table{
        fse.buildTable(&sequences.literals_length_distribution, 6),
        fse.buildTable(&sequences.offset_distribution, 5),
        fse.buildTable(&sequences.match_length_distribution, 6),
    };
    var reader: bits.BackwardReader = try .init(section[header.count_len + 1 ..]);
    var states: [alphabet_count]u16 = undefined;
    for (description_order) |alphabet| {
        const index = @backingInt(alphabet);
        states[index] = reader.readBits(tables[index].log);
    }
    while (result.count < header.sequence_count) : (result.count += 1) {
        // The decoder's read order: offset, match length, literals length.
        const offset_index = @backingInt(Alphabet.offsets);
        const match_index = @backingInt(Alphabet.match_lengths);
        const literal_index = @backingInt(Alphabet.literals_lengths);
        const offset_cell = tables[offset_index].entry(states[offset_index]);
        const match_cell = tables[match_index].entry(states[match_index]);
        const literal_cell = tables[literal_index].entry(states[literal_index]);
        const offset_code = offset_cell.symbol;
        const match_code = match_cell.symbol;
        const literal_code = literal_cell.symbol;
        const offset_value = sequences.offset_codes[offset_code].baseline +
            reader.readBits32(sequences.offset_codes[offset_code].extra_bits);
        const match_length = sequences.match_length_codes[match_code].baseline +
            reader.readBits32(sequences.match_length_codes[match_code].extra_bits);
        const literals_length = sequences.literals_length_codes[literal_code].baseline +
            reader.readBits32(sequences.literals_length_codes[literal_code].extra_bits);
        result.sequences[result.count] = .{
            .literals_length = literals_length,
            .match_length = match_length,
            .offset_value = offset_value,
        };
        if (result.count + 1 < header.sequence_count) {
            states[@backingInt(Alphabet.literals_lengths)] =
                literal_cell.baseline + reader.readBits(literal_cell.num_bits);
            states[@backingInt(Alphabet.match_lengths)] =
                match_cell.baseline + reader.readBits(match_cell.num_bits);
            states[@backingInt(Alphabet.offsets)] =
                offset_cell.baseline + reader.readBits(offset_cell.num_bits);
        }
    }
    try testing.expect(reader.isConsumed());
    return result;
}

test "the writer reproduces the reference encoder's own sequences section" {
    // RFC 8878 §3.1.1.3.2 — a real `zstd -5` frame's Predefined-mode section
    // (`golden.sequences_predefined_section`) re-encoded from the sequences
    // its own bits carry. The values are read back out of the reference bytes
    // with the decoder's tables, so the writer is pinned against the
    // reference's whole section: the count, the modes byte, the initial-state
    // choices, and every transition and extra bit must land where the CLI put
    // them.
    const section = golden.sequences_predefined_section;
    const decoded = try decodePredefinedSequences(&section);
    try testing.expect(decoded.count > 0);
    var target: [4096]u8 = undefined;
    var state: State = .empty;
    const written = try write(&target, decoded.sequences[0..decoded.count], &state, .fast);
    try testing.expectEqualSlices(u8, &section, target[0..written]);
}
