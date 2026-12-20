//! The reference's one-pass fragment compressor (q0; google/brotli v1.2.1
//! `c/enc/compress_fragment.c`, adapted from snappy): one-pass match finding
//! and bit emission, the 64-command + 64-distance compact alphabet with its
//! depth/bits remap, the initial 448-bit command code, the 98,304-byte first
//! block and 65,536-byte merged blocks, the sampled literal-code builder,
//! the sampled ShouldMergeBlock, the in-place MLEN patch, and the
//! uncompressed-mode and whole-chunk rewrites.
//!
//! Format: docs/specs/rfc7932-brotli.txt. Attribution: THIRD_PARTY.md.

const std = @import("std");
const assert = std.debug.assert;

const fastmem = @import("fastmem");

const common = @import("common.zig");
const bits_mod = @import("encode_bits.zig");
const fragment_common = @import("encode_fragment_common.zig");
const EmitError = fragment_common.EmitError;
const FragmentArena = fragment_common.FragmentArena;
const Storage = fragment_common.Storage;
const huffman = @import("encode_huffman.zig");
const math = @import("encode_math.zig");
const params = @import("encode_params.zig");

const first_block_size: usize = 3 << 15;
const merge_block_size: usize = 1 << 16;
const min_match_len: usize = 5;
const min_match_bits: u6 = 5;
const min_ratio: usize = 980;
const merge_sample_rate: usize = 43;
const literal_sample_rate: usize = 29;

/// `BrotliOnePassArena`'s initial command/distance codes
/// (`InitCommandPrefixCodes` in `encode.c`).
const default_command_depths = [128]u8{
    0,  4,  4,  5,  6,  6,  7,  7,  7,  7,  7,  8,  8,  8,  8,  8,
    0,  0,  0,  4,  4,  4,  4,  4,  5,  5,  6,  6,  6,  6,  7,  7,
    7,  7,  10, 10, 10, 10, 10, 10, 0,  4,  4,  5,  5,  5,  6,  6,
    7,  8,  8,  9,  10, 10, 10, 10, 10, 10, 10, 10, 10, 10, 10, 10,
    5,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,
    6,  6,  6,  6,  6,  6,  5,  5,  5,  5,  5,  5,  4,  4,  4,  4,
    4,  4,  4,  5,  5,  5,  5,  5,  5,  6,  6,  7,  7,  7,  8,  10,
    12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 0,  0,  0,  0,
};
const default_command_bits = [128]u16{
    0,    0,    8,    9,    3,   35,   7,    71,   39,  103,  23,   47,
    175,  111,  239,  31,   0,   0,    0,    4,    12,  2,    10,   6,
    13,   29,   11,   43,   27,  59,   87,   55,   15,  79,   319,  831,
    191,  703,  447,  959,  0,   14,   1,    25,   5,   21,   19,   51,
    119,  159,  95,   223,  479, 991,  63,   575,  127, 639,  383,  895,
    255,  767,  511,  1023, 14,  0,    0,    0,    0,   0,    0,    0,
    0,    0,    0,    0,    0,   0,    0,    0,    27,  59,   7,    39,
    23,   55,   30,   1,    17,  9,    25,   5,    0,   8,    4,    12,
    2,    10,   6,    21,   13,  29,   3,    19,   11,  15,   47,   31,
    95,   63,   127,  255,  767, 2815, 1791, 3839, 511, 2559, 1535, 3583,
    1023, 3071, 2047, 4095, 0,   0,    0,    0,
};
const default_command_code = [57]u8{
    0xFF, 0x77, 0xD5, 0xBF, 0xE7, 0xDE, 0xEA, 0x9E, 0x51, 0x5D, 0xDE, 0xC6,
    0x70, 0x57, 0xBC, 0x58, 0x58, 0x58, 0xD8, 0xD8, 0x58, 0xD5, 0xCB, 0x8C,
    0xEA, 0xE0, 0xC3, 0x87, 0x1F, 0x83, 0xC1, 0x60, 0x1C, 0x67, 0xB2, 0xAA,
    0x06, 0x83, 0xC1, 0x60, 0x30, 0x18, 0xCC, 0xA1, 0xCE, 0x88, 0x54, 0x94,
    0x46, 0xE1, 0xB0, 0xD0, 0x4E, 0xB2, 0xF7, 0x04, 0x00,
};
const cmd_histo_seed = [128]u32{
    0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 0, 0, 0, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 0, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 0, 0, 0, 0,
};

/// The reference's `InitCommandPrefixCodes`: the first meta-block's
/// command/distance code tables and their pre-compressed 448-bit form.
pub fn initCommandPrefixCodes(arena: *FragmentArena) void {
    for (default_command_depths, 0..) |value, i| arena.cmd_depth[i] = value;
    for (default_command_bits, 0..) |value, i| arena.cmd_bits[i] = value;
    for (default_command_code, 0..) |value, i| arena.cmd_code[i] = value;
    arena.cmd_code_numbits = 448;
}

/// The reference's `BuildAndStoreLiteralPrefixCode`: a literal prefix code
/// from the pre-LZ77 input (sampled at rate 29 for >= 32 KiB, with the
/// first-11 weight tweak), stored with the fast builder at max_bits 8.
/// Returns the estimated millibytes-per-char literal ratio.
fn buildAndStoreLiteralPrefixCode(
    arena: *FragmentArena,
    input: []const u8,
    storage: *Storage,
) EmitError!usize {
    fastmem.set(u32, arena.histogram[0..], 0);
    var histogram_total: usize = 0;
    if (input.len < (1 << 15)) {
        for (input) |byte| arena.histogram[byte] += 1;
        histogram_total = input.len;
        for (0..256) |i| {
            const clipped: u32 = @min(arena.histogram[i], 11);
            const adjust: u32 = 2 * clipped;
            arena.histogram[i] += adjust;
            histogram_total += adjust;
        }
    } else {
        var i: usize = 0;
        while (i < input.len) : (i += literal_sample_rate) arena.histogram[input[i]] += 1;
        histogram_total = (input.len + literal_sample_rate - 1) / literal_sample_rate;
        for (0..256) |j| {
            const clipped: u32 = @min(arena.histogram[j], 11);
            const adjust: u32 = 1 + 2 * clipped;
            arena.histogram[j] += adjust;
            histogram_total += adjust;
        }
    }
    try huffman.buildAndStoreHuffmanTreeFast(
        Storage,
        storage,
        &arena.histogram,
        histogram_total,
        8,
        &arena.lit_depth,
        &arena.lit_bits,
        &arena.tree,
    );
    var literal_ratio: usize = 0;
    for (0..256) |i| {
        if (arena.histogram[i] != 0) {
            literal_ratio += @as(usize, arena.histogram[i]) * arena.lit_depth[i];
        }
    }
    return (literal_ratio * 125) / histogram_total;
}

/// The reference's `BuildAndStoreCommandPrefixCode`: builds the 64-symbol
/// command and 64-symbol distance trees with the general builder, computes
/// the command bits through the compact-to-full alphabet remap hoops, and
/// stores the full 704-symbol command tree and 64-symbol distance tree.
fn buildAndStoreCommandPrefixCode(arena: *FragmentArena, storage: *Storage) EmitError!void {
    // aarch64-macos takes fastmem's generic Zig unroll path; raise the quota.
    @setEvalBranchQuota(100_000);
    fastmem.set(u8, arena.tmp_depth[0..], 0);
    huffman.createTree(
        arena.cmd_histo[0..64],
        15,
        &arena.tree,
        arena.cmd_depth[0..64],
    );
    huffman.createTree(
        arena.cmd_histo[64..128],
        14,
        &arena.tree,
        arena.cmd_depth[64..128],
    );
    fastmem.copy(u8, arena.tmp_depth[0..24], arena.cmd_depth[0..24]);
    fastmem.copy(u8, arena.tmp_depth[24..32], arena.cmd_depth[40..48]);
    fastmem.copy(u8, arena.tmp_depth[32..40], arena.cmd_depth[24..32]);
    fastmem.copy(u8, arena.tmp_depth[40..48], arena.cmd_depth[48..56]);
    fastmem.copy(u8, arena.tmp_depth[48..56], arena.cmd_depth[32..40]);
    fastmem.copy(u8, arena.tmp_depth[56..64], arena.cmd_depth[56..64]);
    huffman.convertBitDepthsToSymbols(arena.tmp_depth[0..64], arena.tmp_bits[0..64]);
    fastmem.copy(u16, arena.cmd_bits[0..24], arena.tmp_bits[0..24]);
    fastmem.copy(u16, arena.cmd_bits[24..32], arena.tmp_bits[32..40]);
    fastmem.copy(u16, arena.cmd_bits[32..40], arena.tmp_bits[48..56]);
    fastmem.copy(u16, arena.cmd_bits[40..48], arena.tmp_bits[24..32]);
    fastmem.copy(u16, arena.cmd_bits[48..56], arena.tmp_bits[40..48]);
    fastmem.copy(u16, arena.cmd_bits[56..64], arena.tmp_bits[56..64]);
    huffman.convertBitDepthsToSymbols(arena.cmd_depth[64..128], arena.cmd_bits[64..128]);
    fastmem.set(u8, arena.tmp_depth[0..64], 0);
    fastmem.copy(u8, arena.tmp_depth[0..8], arena.cmd_depth[0..8]);
    fastmem.copy(u8, arena.tmp_depth[64..72], arena.cmd_depth[8..16]);
    fastmem.copy(u8, arena.tmp_depth[128..136], arena.cmd_depth[16..24]);
    fastmem.copy(u8, arena.tmp_depth[192..200], arena.cmd_depth[24..32]);
    fastmem.copy(u8, arena.tmp_depth[384..392], arena.cmd_depth[32..40]);
    for (0..8) |i| {
        arena.tmp_depth[128 + 8 * i] = arena.cmd_depth[40 + i];
        arena.tmp_depth[256 + 8 * i] = arena.cmd_depth[48 + i];
        arena.tmp_depth[448 + 8 * i] = arena.cmd_depth[56 + i];
    }
    try huffman.storeHuffmanTree(
        Storage,
        storage,
        arena.tmp_depth[0..],
        &arena.tree,
        &arena.emit,
    );
    try huffman.storeHuffmanTree(
        Storage,
        storage,
        arena.cmd_depth[64..128],
        &arena.tree,
        &arena.emit,
    );
}

fn emitInsertLen(
    insertlen: usize,
    arena: *FragmentArena,
    storage: *Storage,
) EmitError!void {
    if (insertlen < 6) {
        const code = insertlen + 40;
        try storage.writeBits(arena.cmd_bits[code], @intCast(arena.cmd_depth[code]));
        arena.cmd_histo[code] += 1;
    } else if (insertlen < 130) {
        const tail = insertlen - 2;
        const nbits = math.log2FloorNonZero(tail) - 1;
        const prefix = tail >> @intCast(nbits);
        const inscode = (nbits << 1) + prefix + 42;
        try storage.writeBits(arena.cmd_bits[inscode], @intCast(arena.cmd_depth[inscode]));
        try storage.writeBits(tail - (prefix << @intCast(nbits)), @intCast(nbits));
        arena.cmd_histo[inscode] += 1;
    } else if (insertlen < 2114) {
        const tail = insertlen - 66;
        const nbits = math.log2FloorNonZero(tail);
        const code = nbits + 50;
        try storage.writeBits(arena.cmd_bits[code], @intCast(arena.cmd_depth[code]));
        try storage.writeBits(tail - (@as(usize, 1) << @intCast(nbits)), @intCast(nbits));
        arena.cmd_histo[code] += 1;
    } else {
        try storage.writeBits(arena.cmd_bits[61], @intCast(arena.cmd_depth[61]));
        try storage.writeBits(insertlen - 2114, 12);
        arena.cmd_histo[61] += 1;
    }
}

fn emitLongInsertLen(
    insertlen: usize,
    arena: *FragmentArena,
    storage: *Storage,
) EmitError!void {
    if (insertlen < 22594) {
        try storage.writeBits(arena.cmd_bits[62], @intCast(arena.cmd_depth[62]));
        try storage.writeBits(insertlen - 6210, 14);
        arena.cmd_histo[62] += 1;
    } else {
        try storage.writeBits(arena.cmd_bits[63], @intCast(arena.cmd_depth[63]));
        try storage.writeBits(insertlen - 22594, 24);
        arena.cmd_histo[63] += 1;
    }
}

fn emitCopyLen(copylen: usize, arena: *FragmentArena, storage: *Storage) EmitError!void {
    if (copylen < 10) {
        const code = copylen + 14;
        try storage.writeBits(arena.cmd_bits[code], @intCast(arena.cmd_depth[code]));
        arena.cmd_histo[code] += 1;
    } else if (copylen < 134) {
        const tail = copylen - 6;
        const nbits = math.log2FloorNonZero(tail) - 1;
        const prefix = tail >> @intCast(nbits);
        const code = (nbits << 1) + prefix + 20;
        try storage.writeBits(arena.cmd_bits[code], @intCast(arena.cmd_depth[code]));
        try storage.writeBits(tail - (prefix << @intCast(nbits)), @intCast(nbits));
        arena.cmd_histo[code] += 1;
    } else if (copylen < 2118) {
        const tail = copylen - 70;
        const nbits = math.log2FloorNonZero(tail);
        const code = nbits + 28;
        try storage.writeBits(arena.cmd_bits[code], @intCast(arena.cmd_depth[code]));
        try storage.writeBits(tail - (@as(usize, 1) << @intCast(nbits)), @intCast(nbits));
        arena.cmd_histo[code] += 1;
    } else {
        try storage.writeBits(arena.cmd_bits[39], @intCast(arena.cmd_depth[39]));
        try storage.writeBits(copylen - 2118, 24);
        arena.cmd_histo[39] += 1;
    }
}

fn emitCopyLenLastDistance(
    copylen: usize,
    arena: *FragmentArena,
    storage: *Storage,
) EmitError!void {
    if (copylen < 12) {
        const code = copylen - 4;
        try storage.writeBits(arena.cmd_bits[code], @intCast(arena.cmd_depth[code]));
        arena.cmd_histo[code] += 1;
    } else if (copylen < 72) {
        const tail = copylen - 8;
        const nbits = math.log2FloorNonZero(tail) - 1;
        const prefix = tail >> @intCast(nbits);
        const code = (nbits << 1) + prefix + 4;
        try storage.writeBits(arena.cmd_bits[code], @intCast(arena.cmd_depth[code]));
        try storage.writeBits(tail - (prefix << @intCast(nbits)), @intCast(nbits));
        arena.cmd_histo[code] += 1;
    } else if (copylen < 136) {
        const tail = copylen - 8;
        const code = (tail >> 5) + 30;
        try storage.writeBits(arena.cmd_bits[code], @intCast(arena.cmd_depth[code]));
        try storage.writeBits(tail & 31, 5);
        try storage.writeBits(arena.cmd_bits[64], @intCast(arena.cmd_depth[64]));
        arena.cmd_histo[code] += 1;
        arena.cmd_histo[64] += 1;
    } else if (copylen < 2120) {
        const tail = copylen - 72;
        const nbits = math.log2FloorNonZero(tail);
        const code = nbits + 28;
        try storage.writeBits(arena.cmd_bits[code], @intCast(arena.cmd_depth[code]));
        try storage.writeBits(tail - (@as(usize, 1) << @intCast(nbits)), @intCast(nbits));
        try storage.writeBits(arena.cmd_bits[64], @intCast(arena.cmd_depth[64]));
        arena.cmd_histo[code] += 1;
        arena.cmd_histo[64] += 1;
    } else {
        try storage.writeBits(arena.cmd_bits[39], @intCast(arena.cmd_depth[39]));
        try storage.writeBits(copylen - 2120, 24);
        try storage.writeBits(arena.cmd_bits[64], @intCast(arena.cmd_depth[64]));
        arena.cmd_histo[39] += 1;
        arena.cmd_histo[64] += 1;
    }
}

fn emitDistance(distance: usize, arena: *FragmentArena, storage: *Storage) EmitError!void {
    const d = distance + 3;
    const nbits = math.log2FloorNonZero(d) - 1;
    const prefix = (d >> @intCast(nbits)) & 1;
    const offset = (2 + prefix) << @intCast(nbits);
    const distcode = 2 * (nbits - 1) + prefix + 80;
    try storage.writeBits(arena.cmd_bits[distcode], @intCast(arena.cmd_depth[distcode]));
    try storage.writeBits(d - offset, @intCast(nbits));
    arena.cmd_histo[distcode] += 1;
}

fn emitLiterals(
    input: []const u8,
    start: usize,
    len: usize,
    arena: *const FragmentArena,
    storage: *Storage,
) EmitError!void {
    for (input[start..][0..len]) |lit| {
        try storage.writeBits(arena.lit_bits[lit], @intCast(arena.lit_depth[lit]));
    }
}

/// The reference's `ShouldMergeBlock`: sample the next 65,536-byte block at
/// rate 43 and compare the sampled literal cost with the current block's
/// literal depths; true when the sample says merging pays.
fn shouldMergeBlock(data: []const u8, depths: []const u8) bool {
    var histo: [256]u32 = @splat(0);
    var i: usize = 0;
    while (i < data.len) : (i += merge_sample_rate) histo[data[i]] += 1;
    const total = (data.len + merge_sample_rate - 1) / merge_sample_rate;
    var r: f64 = (math.fastLog2(total) + 0.5) * @as(f64, @floatFromInt(total)) + 200;
    for (0..256) |j| {
        r -= @as(f64, @floatFromInt(histo[j])) *
            (@as(f64, @floatFromInt(depths[j])) + math.fastLog2(histo[j]));
    }
    return r >= 0.0;
}

/// The reference's `ShouldUseUncompressedMode`: a long literal insert whose
/// preceding compressed span is small enough (and the block's literal ratio
/// above 980 millibytes/char) switches the meta-block to the uncompressed
/// form.
fn shouldUseUncompressedMode(
    metablock_start: usize,
    next_emit: usize,
    insertlen: usize,
    literal_ratio: usize,
) bool {
    const compressed = next_emit - metablock_start;
    if (compressed * 50 > insertlen) return false;
    return literal_ratio > min_ratio;
}

/// The reference's after-copy table update: the three positions before `ip`
/// and the hash at `ip` are stored; returns the candidate offset formerly in
/// the `ip` hash slot.
fn updateAfterCopy(
    input: []const u8,
    table: []u32,
    ip: usize,
    shift: u6,
) usize {
    assert(ip >= 3);
    const input_bytes = common.readInt(u64, input[ip - 3 ..][0..8]);
    const prev0 = fragment_common.hashBytesAtOffset(input_bytes, 0, shift, min_match_bits);
    table[prev0] = @intCast(ip - 3);
    const prev1 = fragment_common.hashBytesAtOffset(input_bytes, 1, shift, min_match_bits);
    table[prev1] = @intCast(ip - 2);
    const prev2 = fragment_common.hashBytesAtOffset(input_bytes, 2, shift, min_match_bits);
    table[prev2] = @intCast(ip - 1);
    const cur_hash = fragment_common.hashBytesAtOffset(input_bytes, 3, shift, min_match_bits);
    const candidate = table[cur_hash];
    table[cur_hash] = @intCast(ip);
    return candidate;
}

const ScanOutcome = union(enum) {
    done: void,
    uncompressed: usize,
};

/// One fragment block's scan: the reference's `emit_commands` through the
/// `emit_remainder` exit (or the long-insert uncompressed-mode trigger).
fn scanBlock(
    arena: *FragmentArena,
    input: []const u8,
    table: []u32,
    shift: u6,
    block_input_off: usize,
    block_size: usize,
    remaining_input_size: usize,
    metablock_start: usize,
    literal_ratio: usize,
    next_emit: *usize,
    storage: *Storage,
) EmitError!ScanOutcome {
    var ip = block_input_off;
    var last_distance: i32 = -1;
    const ip_end = block_input_off + block_size;
    if (block_size >= fragment_common.window_gap) {
        const len_limit: usize = @min(
            block_size - min_match_len,
            remaining_input_size - fragment_common.window_gap,
        );
        const ip_limit = block_input_off + len_limit;
        ip += 1;
        var next_hash = fragment_common.hashAt(input, ip, shift, min_match_bits);
        while (true) {
            var skip: u32 = 32;
            var next_ip = ip;
            var candidate: usize = undefined;
            trawl: while (true) {
                while (true) {
                    const hash = next_hash;
                    const bytes_between_hash_lookups = skip >> 5;
                    skip +%= 1;
                    ip = next_ip;
                    next_ip = ip + bytes_between_hash_lookups;
                    if (next_ip > ip_limit) return .done;
                    next_hash = fragment_common.hashAt(input, next_ip, shift, min_match_bits);
                    const dec = @as(isize, @intCast(ip)) - @as(isize, last_distance);
                    if (fragment_common.isMatchAt(
                        input,
                        ip,
                        @intCast(dec),
                        min_match_bits,
                    )) {
                        if (dec < @as(isize, @intCast(ip))) {
                            table[hash] = @intCast(ip);
                            candidate = @intCast(dec);
                            break;
                        }
                    }
                    const from_table: usize = table[hash];
                    table[hash] = @intCast(ip);
                    if (!fragment_common.isMatchAt(
                        input,
                        ip,
                        from_table,
                        min_match_bits,
                    )) continue;
                    candidate = from_table;
                    break;
                }
                if (ip - candidate > fragment_common.max_distance) continue :trawl;
                break :trawl;
            }
            {
                const base = ip;
                const matched = min_match_len + fragment_common.findMatchLength(
                    input,
                    candidate + min_match_len,
                    ip + min_match_len,
                    (ip_end - ip) - min_match_len,
                );
                const distance = base - candidate;
                const insert = base - next_emit.*;
                ip += matched;
                if (insert < 6210) {
                    try emitInsertLen(insert, arena, storage);
                } else if (shouldUseUncompressedMode(
                    metablock_start,
                    next_emit.*,
                    insert,
                    literal_ratio,
                )) {
                    return .{ .uncompressed = base };
                } else {
                    try emitLongInsertLen(insert, arena, storage);
                }
                try emitLiterals(input, next_emit.*, insert, arena, storage);
                if (last_distance >= 0 and
                    distance == @as(usize, @intCast(last_distance)))
                {
                    try storage.writeBits(arena.cmd_bits[64], @intCast(arena.cmd_depth[64]));
                    arena.cmd_histo[64] += 1;
                } else {
                    try emitDistance(distance, arena, storage);
                    last_distance = @intCast(distance);
                }
                try emitCopyLenLastDistance(matched, arena, storage);
                next_emit.* = ip;
                if (ip >= ip_limit) return .done;
                candidate = updateAfterCopy(input, table, ip, shift);
            }
            while (fragment_common.isMatchAt(input, ip, candidate, min_match_bits)) {
                const base = ip;
                const matched = min_match_len + fragment_common.findMatchLength(
                    input,
                    candidate + min_match_len,
                    ip + min_match_len,
                    (ip_end - ip) - min_match_len,
                );
                if (ip - candidate > fragment_common.max_distance) break;
                ip += matched;
                last_distance = @intCast(base - candidate);
                try emitCopyLen(matched, arena, storage);
                try emitDistance(base - candidate, arena, storage);
                next_emit.* = ip;
                if (ip >= ip_limit) return .done;
                candidate = updateAfterCopy(input, table, ip, shift);
            }
            ip += 1;
            next_hash = fragment_common.hashAt(input, ip, shift, min_match_bits);
        }
    }
    return .done;
}

fn copyInitialCommandCode(arena: *const FragmentArena, storage: *Storage) EmitError!void {
    var i: usize = 0;
    const numbits: usize = arena.cmd_code_numbits;
    while (i + 7 < numbits) : (i += 8) {
        try storage.writeBits(arena.cmd_code[i >> 3], 8);
    }
    try storage.writeBits(arena.cmd_code[numbits >> 3], @intCast(numbits & 7));
}

fn compressFragmentFastImpl(
    arena: *FragmentArena,
    input: []const u8,
    is_last: bool,
    table: []u32,
    table_bits: u6,
    storage: *Storage,
) EmitError!void {
    const shift: u6 = @intCast(64 - @as(usize, table_bits));
    var input_off: usize = 0;
    var remaining = input.len;
    var block_size: usize = @min(remaining, first_block_size);
    var total_block_size: usize = block_size;
    var metablock_start: usize = 0;
    var mlen_storage_ix = storage.pos + 3;
    var next_emit: usize = 0;
    fragment_common.storeMetaBlockHeader(storage, block_size, false);
    try storage.writeBits(0, 13);
    var literal_ratio = try buildAndStoreLiteralPrefixCode(
        arena,
        input[0..block_size],
        storage,
    );
    try copyInitialCommandCode(arena, storage);
    while (true) {
        for (cmd_histo_seed, 0..) |value, i| arena.cmd_histo[i] = value;
        const outcome = try scanBlock(
            arena,
            input,
            table,
            shift,
            input_off,
            block_size,
            remaining,
            metablock_start,
            literal_ratio,
            &next_emit,
            storage,
        );
        switch (outcome) {
            .done => {
                const ip_end = input_off + block_size;
                input_off += block_size;
                remaining -= block_size;
                block_size = @min(remaining, merge_block_size);
                if (remaining > 0 and
                    total_block_size + block_size <= (1 << 20) and
                    shouldMergeBlock(
                        input[input_off..][0..block_size],
                        arena.lit_depth[0..],
                    ))
                {
                    total_block_size += block_size;
                    storage.patchBits(
                        20,
                        @intCast(total_block_size - 1),
                        mlen_storage_ix,
                    );
                    continue;
                }
                if (next_emit < ip_end) {
                    const insert = ip_end - next_emit;
                    if (insert < 6210) {
                        try emitInsertLen(insert, arena, storage);
                        try emitLiterals(input, next_emit, insert, arena, storage);
                    } else if (shouldUseUncompressedMode(
                        metablock_start,
                        next_emit,
                        insert,
                        literal_ratio,
                    )) {
                        storage.rewind(mlen_storage_ix - 3);
                        fragment_common.storeUncompressedMetaBlock(
                            storage,
                            input[metablock_start..ip_end],
                        );
                    } else {
                        try emitLongInsertLen(insert, arena, storage);
                        try emitLiterals(input, next_emit, insert, arena, storage);
                    }
                }
                next_emit = ip_end;
            },
            .uncompressed => |base| {
                storage.rewind(mlen_storage_ix - 3);
                fragment_common.storeUncompressedMetaBlock(
                    storage,
                    input[metablock_start..base],
                );
                remaining -= base - input_off;
                input_off = base;
                next_emit = base;
            },
        }
        if (remaining > 0) {
            metablock_start = input_off;
            block_size = @min(remaining, first_block_size);
            total_block_size = block_size;
            mlen_storage_ix = storage.pos + 3;
            fragment_common.storeMetaBlockHeader(storage, block_size, false);
            try storage.writeBits(0, 13);
            literal_ratio = try buildAndStoreLiteralPrefixCode(
                arena,
                input[input_off..][0..block_size],
                storage,
            );
            try buildAndStoreCommandPrefixCode(arena, storage);
            continue;
        }
        if (!is_last) {
            fastmem.set(u8, arena.cmd_code[0..], 0);
            arena.cmd_code_numbits = 0;
            var save: Storage = .over(arena.cmd_code[0..]);
            try buildAndStoreCommandPrefixCode(arena, &save);
            arena.cmd_code_numbits = @intCast(save.pos);
        }
        break;
    }
}

/// The reference's `BrotliCompressFragmentFast` over one CLI read chunk: the
/// fragment compressor for `input` at the given zeroed `table` (its length
/// is the call's table size) and `storage`. `is_last` appends the
/// ISLAST+ISLASTEMPTY pair; the whole-chunk rewrite replaces the chunk's
/// bits with one uncompressed meta-block when the fragment grew past
/// `31 + input_size * 8` bits.
pub fn compressFragmentFast(
    arena: *FragmentArena,
    input: []const u8,
    is_last: bool,
    table: []u32,
    storage: *Storage,
) EmitError!void {
    const initial_storage_ix = storage.pos;
    if (input.len == 0) {
        assert(is_last);
        try storage.writeBits(1, 1);
        try storage.writeBits(1, 1);
        try storage.byteAlign();
        return;
    }
    const table_bits = fragment_common.tableBits(table.len);
    assert(table_bits == 9 or table_bits == 11 or table_bits == 13 or table_bits == 15);
    try compressFragmentFastImpl(arena, input, is_last, table, table_bits, storage);
    if (storage.pos - initial_storage_ix > 31 + (input.len << 3)) {
        storage.rewind(initial_storage_ix);
        fragment_common.storeUncompressedMetaBlock(storage, input);
    }
    if (is_last) {
        try storage.writeBits(1, 1);
        try storage.writeBits(1, 1);
        try storage.byteAlign();
    }
}

/// The q0 header's WGIN floor: `max(lgwin, 18)`, the reference's fast-path
/// rule (`encode.c`).
pub fn headerWindowBits(lgwin: u6) u6 {
    return @max(lgwin, 18);
}

/// Run the CLI's file-form chunk walk over `source` with the q0 header
/// prepended. `storage` is either a counting pass (learning the exact
/// length) or the writing pass over `target[0..len]`; both run the same
/// code and therefore the same rewrites and merges.
fn runChunks(
    arena: *FragmentArena,
    storage: *Storage,
    source: []const u8,
    lgwin: u6,
) EmitError!void {
    var table: [1 << 15]u32 = undefined;
    const header = bits_mod.windowHeader(headerWindowBits(lgwin));
    try storage.writeBits(header.value, header.bits);
    const exact_multiple = source.len != 0 and source.len % fragment_common.cli_read_buffer == 0;
    var offset: usize = 0;
    while (offset < source.len) {
        const chunk_len: usize = @min(
            fragment_common.cli_read_buffer,
            source.len - offset,
        );
        const chunk = source[offset..][0..chunk_len];
        const is_last = !exact_multiple and offset + chunk_len == source.len;
        const table_size = fragment_common.hashTableSize(0, chunk_len);
        fragment_common.zeroTable(table[0..], table_size);
        try compressFragmentFast(arena, chunk, is_last, table[0..table_size], storage);
        offset += chunk.len;
        if (is_last) break;
    }
    if (source.len == 0 or exact_multiple) {
        const table_size = fragment_common.hashTableSize(0, 0);
        fragment_common.zeroTable(table[0..], table_size);
        try compressFragmentFast(arena, &.{}, true, table[0..table_size], storage);
    }
}

/// One-shot q0: byte-identical to the pinned CLI's file form at `brotli -q 0`
/// (auto window sized to the input, header window floor 18, 512-KiB read
/// chunks and EOF corner). Runs the fragment once as a counter to learn the
/// exact stream length and once into `target`, returning `BufferTooSmall`
/// before any write when the target cannot hold it.
pub fn compress(source: []const u8, target: []u8) error{BufferTooSmall}!usize {
    const lgwin = params.windowBitsFor(source.len);
    var count_arena: FragmentArena = undefined;
    initCommandPrefixCodes(&count_arena);
    var counter: Storage = .counting();
    runChunks(&count_arena, &counter, source, lgwin) catch unreachable;
    assert(counter.pos % 8 == 0);
    const len = counter.pos / 8;
    if (len > target.len) return error.BufferTooSmall;
    fastmem.set(u8, target[0..len], 0);
    var arena: FragmentArena = undefined;
    initCommandPrefixCodes(&arena);
    var writer: Storage = .over(target[0..len]);
    runChunks(&arena, &writer, source, lgwin) catch unreachable;
    assert(writer.pos == counter.pos);
    return len;
}
