//! The reference's two-pass fragment compressor (q1; google/brotli v1.2.1
//! `c/enc/compress_fragment_two_pass.c`): a first pass records commands and
//! literals into bounded buffers, and a second pass builds the block's
//! prefix codes from the real histograms and emits it (or stores the block
//! uncompressed). The 8..17-bit fragment table, the `min_match` 4/6 rule, the
//! 128-KiB blocks, the per-block fast literal tree and fresh 64+64
//! command/distance trees with q1's remap hoops, and the whole-chunk rewrite
//! are ported as written.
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

const block_size_max: usize = 1 << 17;
const min_ratio: f64 = 0.98;
const sample_rate: usize = 43;

// The reference's `kNumExtraBits` (the combined 128-symbol code buffer:
// 0..23 insert, 24..63 copy, 64..127 distance) and `kInsertOffset`.
const num_extra_bits = [128]u32{
    0,  0,  0,  0,  0,  0,  1,  1,  2,  2,  3,  3,  4,  4,  5,  5,
    6,  7,  8,  9,  10, 12, 14, 24, 0,  0,  0,  0,  0,  0,  0,  0,
    1,  1,  2,  2,  3,  3,  4,  4,  0,  0,  0,  0,  0,  0,  0,  0,
    1,  1,  2,  2,  3,  3,  4,  4,  5,  5,  6,  7,  8,  9,  10, 24,
    0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,
    1,  1,  2,  2,  3,  3,  4,  4,  5,  5,  6,  6,  7,  7,  8,  8,
    9,  9,  10, 10, 11, 11, 12, 12, 13, 13, 14, 14, 15, 15, 16, 16,
    17, 17, 18, 18, 19, 19, 20, 20, 21, 21, 22, 22, 23, 23, 24, 24,
};
const insert_offset = [24]u32{
    0,  1,  2,  3,  4,   5,   6,   8,   10,   14,   18,   26,
    34, 50, 66, 98, 130, 194, 322, 578, 1090, 2114, 6210, 22594,
};

/// The two-pass command and literal buffers for one block.
const CommandList = struct {
    commands: []u32,
    literals: []u8,
    num_commands: usize = 0,
    num_literals: usize = 0,

    fn pushCommand(self: *CommandList, value: u32) void {
        assert(self.num_commands < self.commands.len);
        self.commands[self.num_commands] = value;
        self.num_commands += 1;
    }

    fn pushLiterals(self: *CommandList, bytes: []const u8) void {
        assert(self.num_literals + bytes.len <= self.literals.len);
        fastmem.copy(u8, self.literals[self.num_literals..][0..bytes.len], bytes);
        self.num_literals += bytes.len;
    }
};

fn emitInsertLenCmd(insertlen: usize, cmds: *CommandList) void {
    if (insertlen < 6) {
        cmds.pushCommand(@intCast(insertlen));
    } else if (insertlen < 130) {
        const tail = insertlen - 2;
        const nbits = math.log2FloorNonZero(tail) - 1;
        const prefix = tail >> @intCast(nbits);
        const inscode = (nbits << 1) + prefix + 2;
        const extra = tail - (prefix << @intCast(nbits));
        cmds.pushCommand(@intCast(inscode | (extra << 8)));
    } else if (insertlen < 2114) {
        const tail = insertlen - 66;
        const nbits = math.log2FloorNonZero(tail);
        const code = nbits + 10;
        const extra = tail - (@as(usize, 1) << @intCast(nbits));
        cmds.pushCommand(@intCast(code | (extra << 8)));
    } else if (insertlen < 6210) {
        const extra = insertlen - 2114;
        cmds.pushCommand(@intCast(21 | (extra << 8)));
    } else if (insertlen < 22594) {
        const extra = insertlen - 6210;
        cmds.pushCommand(@intCast(22 | (extra << 8)));
    } else {
        const extra = insertlen - 22594;
        cmds.pushCommand(@intCast(23 | (extra << 8)));
    }
}

fn emitCopyLenCmd(copylen: usize, cmds: *CommandList) void {
    if (copylen < 10) {
        cmds.pushCommand(@intCast(copylen + 38));
    } else if (copylen < 134) {
        const tail = copylen - 6;
        const nbits = math.log2FloorNonZero(tail) - 1;
        const prefix = tail >> @intCast(nbits);
        const code = (nbits << 1) + prefix + 44;
        const extra = tail - (prefix << @intCast(nbits));
        cmds.pushCommand(@intCast(code | (extra << 8)));
    } else if (copylen < 2118) {
        const tail = copylen - 70;
        const nbits = math.log2FloorNonZero(tail);
        const code = nbits + 52;
        const extra = tail - (@as(usize, 1) << @intCast(nbits));
        cmds.pushCommand(@intCast(code | (extra << 8)));
    } else {
        const extra = copylen - 2118;
        cmds.pushCommand(@intCast(63 | (extra << 8)));
    }
}

fn emitCopyLenLastDistanceCmd(copylen: usize, cmds: *CommandList) void {
    if (copylen < 12) {
        cmds.pushCommand(@intCast(copylen + 20));
    } else if (copylen < 72) {
        const tail = copylen - 8;
        const nbits = math.log2FloorNonZero(tail) - 1;
        const prefix = tail >> @intCast(nbits);
        const code = (nbits << 1) + prefix + 28;
        const extra = tail - (prefix << @intCast(nbits));
        cmds.pushCommand(@intCast(code | (extra << 8)));
    } else if (copylen < 136) {
        const tail = copylen - 8;
        const code = (tail >> 5) + 54;
        const extra = tail & 31;
        cmds.pushCommand(@intCast(code | (extra << 8)));
        cmds.pushCommand(64);
    } else if (copylen < 2120) {
        const tail = copylen - 72;
        const nbits = math.log2FloorNonZero(tail);
        const code = nbits + 52;
        const extra = tail - (@as(usize, 1) << @intCast(nbits));
        cmds.pushCommand(@intCast(code | (extra << 8)));
        cmds.pushCommand(64);
    } else {
        const extra = copylen - 2120;
        cmds.pushCommand(@intCast(63 | (extra << 8)));
        cmds.pushCommand(64);
    }
}

fn emitDistanceCmd(distance: usize, cmds: *CommandList) void {
    const d = distance + 3;
    const nbits = math.log2FloorNonZero(d) - 1;
    const prefix = (d >> @intCast(nbits)) & 1;
    const offset = (2 + prefix) << @intCast(nbits);
    const distcode = 2 * (nbits - 1) + prefix + 80;
    const extra = d - offset;
    cmds.pushCommand(@intCast(distcode | (extra << 8)));
}

/// The reference's first after-copy table update (`CreateCommands`' main
/// match path): min_match 4 stores offsets 3, 0, 1, 0 (the C source's
/// quirk), min_match 6 stores the five positions before and at `ip`.
fn updateTableFirst(
    input: []const u8,
    table: []u32,
    ip: usize,
    shift: u6,
    min_match: u6,
) usize {
    if (min_match == 4) {
        assert(ip >= 3);
        const input_bytes = common.readInt(u64, input[ip - 3 ..][0..8]);
        const cur_hash = fragment_common.hashBytesAtOffset(input_bytes, 3, shift, 4);
        const prev0 = fragment_common.hashBytesAtOffset(input_bytes, 0, shift, 4);
        table[prev0] = @intCast(ip - 3);
        const prev1 = fragment_common.hashBytesAtOffset(input_bytes, 1, shift, 4);
        table[prev1] = @intCast(ip - 2);
        table[prev0] = @intCast(ip - 1);
        const candidate = table[cur_hash];
        table[cur_hash] = @intCast(ip);
        return candidate;
    }
    assert(ip >= 5);
    var input_bytes = common.readInt(u64, input[ip - 5 ..][0..8]);
    const p0 = fragment_common.hashBytesAtOffset(input_bytes, 0, shift, 6);
    table[p0] = @intCast(ip - 5);
    const p1 = fragment_common.hashBytesAtOffset(input_bytes, 1, shift, 6);
    table[p1] = @intCast(ip - 4);
    const p2 = fragment_common.hashBytesAtOffset(input_bytes, 2, shift, 6);
    table[p2] = @intCast(ip - 3);
    input_bytes = common.readInt(u64, input[ip - 2 ..][0..8]);
    const cur_hash = fragment_common.hashBytesAtOffset(input_bytes, 2, shift, 6);
    const q0 = fragment_common.hashBytesAtOffset(input_bytes, 0, shift, 6);
    table[q0] = @intCast(ip - 2);
    const q1 = fragment_common.hashBytesAtOffset(input_bytes, 1, shift, 6);
    table[q1] = @intCast(ip - 1);
    const candidate = table[cur_hash];
    table[cur_hash] = @intCast(ip);
    return candidate;
}

/// The reference's chained-copy table update (`CreateCommands`'s while
/// loop): min_match 4 stores offsets 3, 0, 1, 2; min_match 6 stores the same
/// five positions as the first update.
fn updateTableChain(
    input: []const u8,
    table: []u32,
    ip: usize,
    shift: u6,
    min_match: u6,
) usize {
    if (min_match == 4) {
        assert(ip >= 3);
        const input_bytes = common.readInt(u64, input[ip - 3 ..][0..8]);
        const cur_hash = fragment_common.hashBytesAtOffset(input_bytes, 3, shift, 4);
        const prev0 = fragment_common.hashBytesAtOffset(input_bytes, 0, shift, 4);
        table[prev0] = @intCast(ip - 3);
        const prev1 = fragment_common.hashBytesAtOffset(input_bytes, 1, shift, 4);
        table[prev1] = @intCast(ip - 2);
        const prev2 = fragment_common.hashBytesAtOffset(input_bytes, 2, shift, 4);
        table[prev2] = @intCast(ip - 1);
        const candidate = table[cur_hash];
        table[cur_hash] = @intCast(ip);
        return candidate;
    }
    assert(ip >= 5);
    var input_bytes = common.readInt(u64, input[ip - 5 ..][0..8]);
    const p0 = fragment_common.hashBytesAtOffset(input_bytes, 0, shift, 6);
    table[p0] = @intCast(ip - 5);
    const p1 = fragment_common.hashBytesAtOffset(input_bytes, 1, shift, 6);
    table[p1] = @intCast(ip - 4);
    const p2 = fragment_common.hashBytesAtOffset(input_bytes, 2, shift, 6);
    table[p2] = @intCast(ip - 3);
    input_bytes = common.readInt(u64, input[ip - 2 ..][0..8]);
    const cur_hash = fragment_common.hashBytesAtOffset(input_bytes, 2, shift, 6);
    const q0 = fragment_common.hashBytesAtOffset(input_bytes, 0, shift, 6);
    table[q0] = @intCast(ip - 2);
    const q1 = fragment_common.hashBytesAtOffset(input_bytes, 1, shift, 6);
    table[q1] = @intCast(ip - 1);
    const candidate = table[cur_hash];
    table[cur_hash] = @intCast(ip);
    return candidate;
}

/// The reference's `CreateCommands`: the first pass over one block, finding
/// matches and appending the compact command codes and literal bytes.
fn createCommands(
    input: []const u8,
    block_input_off: usize,
    block_size: usize,
    remaining_input_size: usize,
    table: []u32,
    table_bits: u6,
    min_match: u6,
    cmds: *CommandList,
) void {
    const shift: u6 = @intCast(64 - @as(usize, table_bits));
    var ip = block_input_off;
    var next_emit = block_input_off;
    var last_distance: i32 = -1;
    const ip_end = block_input_off + block_size;
    if (block_size >= fragment_common.window_gap) {
        const len_limit: usize = @min(
            block_size - min_match,
            remaining_input_size - fragment_common.window_gap,
        );
        const ip_limit = block_input_off + len_limit;
        ip += 1;
        var next_hash = fragment_common.hashAt(input, ip, shift, min_match);
        scan: while (true) {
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
                    if (next_ip > ip_limit) break :scan;
                    next_hash = fragment_common.hashAt(input, next_ip, shift, min_match);
                    const dec = @as(isize, @intCast(ip)) - @as(isize, last_distance);
                    if (fragment_common.isMatchAt(
                        input,
                        ip,
                        @intCast(dec),
                        min_match,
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
                        min_match,
                    )) continue;
                    candidate = from_table;
                    break;
                }
                if (ip - candidate > fragment_common.max_distance) continue :trawl;
                break :trawl;
            }
            {
                const base = ip;
                const matched = min_match + fragment_common.findMatchLength(
                    input,
                    candidate + min_match,
                    ip + min_match,
                    (ip_end - ip) - min_match,
                );
                const distance = base - candidate;
                const insert = base - next_emit;
                ip += matched;
                emitInsertLenCmd(insert, cmds);
                cmds.pushLiterals(input[next_emit..base]);
                if (last_distance >= 0 and
                    distance == @as(usize, @intCast(last_distance)))
                {
                    cmds.pushCommand(64);
                } else {
                    emitDistanceCmd(distance, cmds);
                    last_distance = @intCast(distance);
                }
                emitCopyLenLastDistanceCmd(matched, cmds);
                next_emit = ip;
                if (ip >= ip_limit) break :scan;
                candidate = updateTableFirst(input, table, ip, shift, min_match);
            }
            while (ip - candidate <= fragment_common.max_distance and
                fragment_common.isMatchAt(input, ip, candidate, min_match))
            {
                const base = ip;
                const matched = min_match + fragment_common.findMatchLength(
                    input,
                    candidate + min_match,
                    ip + min_match,
                    (ip_end - ip) - min_match,
                );
                ip += matched;
                last_distance = @intCast(base - candidate);
                emitCopyLenCmd(matched, cmds);
                emitDistanceCmd(base - candidate, cmds);
                next_emit = ip;
                if (ip >= ip_limit) break :scan;
                candidate = updateTableChain(input, table, ip, shift, min_match);
            }
            ip += 1;
            next_hash = fragment_common.hashAt(input, ip, shift, min_match);
        }
    }
    if (next_emit < ip_end) {
        const insert = ip_end - next_emit;
        emitInsertLenCmd(insert, cmds);
        cmds.pushLiterals(input[next_emit..ip_end]);
    }
}

/// The reference's q1 `BuildAndStoreCommandPrefixCode`: the two 64-symbol
/// trees from `cmd_histo`, the q1 compact-command remap hoops, and the full
/// 704-symbol command tree plus the 64-symbol distance tree.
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
    fastmem.copy(u8, arena.tmp_depth[0..24], arena.cmd_depth[24..48]);
    fastmem.copy(u8, arena.tmp_depth[24..32], arena.cmd_depth[0..8]);
    fastmem.copy(u8, arena.tmp_depth[32..40], arena.cmd_depth[48..56]);
    fastmem.copy(u8, arena.tmp_depth[40..48], arena.cmd_depth[8..16]);
    fastmem.copy(u8, arena.tmp_depth[48..56], arena.cmd_depth[56..64]);
    fastmem.copy(u8, arena.tmp_depth[56..64], arena.cmd_depth[16..24]);
    huffman.convertBitDepthsToSymbols(arena.tmp_depth[0..64], arena.tmp_bits[0..64]);
    fastmem.copy(u16, arena.cmd_bits[0..8], arena.tmp_bits[24..32]);
    fastmem.copy(u16, arena.cmd_bits[8..16], arena.tmp_bits[40..48]);
    fastmem.copy(u16, arena.cmd_bits[16..24], arena.tmp_bits[56..64]);
    fastmem.copy(u16, arena.cmd_bits[24..48], arena.tmp_bits[0..24]);
    fastmem.copy(u16, arena.cmd_bits[48..56], arena.tmp_bits[32..40]);
    fastmem.copy(u16, arena.cmd_bits[56..64], arena.tmp_bits[48..56]);
    huffman.convertBitDepthsToSymbols(arena.cmd_depth[64..128], arena.cmd_bits[64..128]);
    fastmem.set(u8, arena.tmp_depth[0..64], 0);
    fastmem.copy(u8, arena.tmp_depth[0..8], arena.cmd_depth[24..32]);
    fastmem.copy(u8, arena.tmp_depth[64..72], arena.cmd_depth[32..40]);
    fastmem.copy(u8, arena.tmp_depth[128..136], arena.cmd_depth[40..48]);
    fastmem.copy(u8, arena.tmp_depth[192..200], arena.cmd_depth[48..56]);
    fastmem.copy(u8, arena.tmp_depth[384..392], arena.cmd_depth[56..64]);
    for (0..8) |i| {
        arena.tmp_depth[128 + 8 * i] = arena.cmd_depth[i];
        arena.tmp_depth[256 + 8 * i] = arena.cmd_depth[8 + i];
        arena.tmp_depth[448 + 8 * i] = arena.cmd_depth[16 + i];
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

/// The reference's `StoreCommands`: build the block's literal tree (fast
/// builder, max_bits 8) and its fresh 64+64 command/distance trees, then
/// emit the command/literal stream in decoder order.
fn storeCommands(
    arena: *FragmentArena,
    literals: []const u8,
    commands: []const u32,
    storage: *Storage,
) EmitError!void {
    fastmem.set(u32, arena.lit_histo[0..], 0);
    fastmem.set(u8, arena.cmd_depth[0..], 0);
    fastmem.set(u16, arena.cmd_bits[0..], 0);
    fastmem.set(u32, arena.cmd_histo[0..], 0);
    for (literals) |lit| arena.lit_histo[lit] += 1;
    try huffman.buildAndStoreHuffmanTreeFast(
        Storage,
        storage,
        &arena.lit_histo,
        literals.len,
        8,
        &arena.lit_depth,
        &arena.lit_bits,
        &arena.tree,
    );
    for (commands) |cmd| {
        const code: u8 = @truncate(cmd & 0xFF);
        assert(code < 128);
        arena.cmd_histo[code] += 1;
    }
    arena.cmd_histo[1] += 1;
    arena.cmd_histo[2] += 1;
    arena.cmd_histo[64] += 1;
    arena.cmd_histo[84] += 1;
    try buildAndStoreCommandPrefixCode(arena, storage);
    var literal_pos: usize = 0;
    for (commands) |cmd| {
        const code: u8 = @truncate(cmd & 0xFF);
        const extra: u32 = cmd >> 8;
        try storage.writeBits(arena.cmd_bits[code], @intCast(arena.cmd_depth[code]));
        try storage.writeBits(extra, @intCast(num_extra_bits[code]));
        if (code < 24) {
            const insert = insert_offset[code] + extra;
            var j: u32 = 0;
            while (j < insert) : (j += 1) {
                const lit = literals[literal_pos];
                literal_pos += 1;
                try storage.writeBits(arena.lit_bits[lit], @intCast(arena.lit_depth[lit]));
            }
        }
    }
    assert(literal_pos == literals.len);
}

/// The reference's `ShouldCompress`: a block whose literals are below 98% of
/// the input compresses; otherwise it samples the input's literal entropy at
/// rate 43 and compares against the 98% bit budget.
fn shouldCompress(input: []const u8, num_literals: usize) bool {
    const corpus_size: f64 = @floatFromInt(input.len);
    if (@as(f64, @floatFromInt(num_literals)) < min_ratio * corpus_size) return true;
    const max_total_bit_cost = corpus_size * 8 * min_ratio / @as(f64, @floatFromInt(sample_rate));
    var histogram: [256]u32 = @splat(0);
    var i: usize = 0;
    while (i < input.len) : (i += sample_rate) histogram[input[i]] += 1;
    return math.bitsEntropy(&histogram) < max_total_bit_cost;
}

fn compressFragmentTwoPassImpl(
    arena: *FragmentArena,
    input: []const u8,
    is_last: bool,
    command_buf: []u32,
    literal_buf: []u8,
    table: []u32,
    table_bits: u6,
    min_match: u6,
    storage: *Storage,
) EmitError!void {
    _ = is_last;
    var input_off: usize = 0;
    var remaining = input.len;
    while (remaining > 0) {
        const block_size: usize = @min(remaining, block_size_max);
        var cmds: CommandList = .{ .commands = command_buf, .literals = literal_buf };
        createCommands(
            input,
            input_off,
            block_size,
            remaining,
            table,
            table_bits,
            min_match,
            &cmds,
        );
        if (shouldCompress(input[input_off..][0..block_size], cmds.num_literals)) {
            fragment_common.storeMetaBlockHeader(storage, block_size, false);
            try storage.writeBits(0, 13);
            try storeCommands(
                arena,
                cmds.literals[0..cmds.num_literals],
                cmds.commands[0..cmds.num_commands],
                storage,
            );
        } else {
            fragment_common.storeUncompressedMetaBlock(
                storage,
                input[input_off..][0..block_size],
            );
        }
        input_off += block_size;
        remaining -= block_size;
    }
}

/// The reference's `BrotliCompressFragmentTwoPass` over one CLI read chunk:
/// the table's length is the call's power-of-two table size (8..17 bits);
/// min_match is 4 up to 15 bits and 6 above. The whole-chunk rewrite
/// replaces the chunk's bits with one uncompressed meta-block when the
/// fragment grew past `31 + input_size * 8` bits; `is_last` appends the
/// ISLAST+ISLASTEMPTY pair.
pub fn compressFragmentTwoPass(
    arena: *FragmentArena,
    input: []const u8,
    is_last: bool,
    command_buf: []u32,
    literal_buf: []u8,
    table: []u32,
    storage: *Storage,
) EmitError!void {
    const initial_storage_ix = storage.pos;
    const table_bits = fragment_common.tableBits(table.len);
    assert(table_bits >= 8);
    assert(table_bits <= 17);
    const min_match: u6 = if (table_bits <= 15) 4 else 6;
    try compressFragmentTwoPassImpl(
        arena,
        input,
        is_last,
        command_buf,
        literal_buf,
        table,
        table_bits,
        min_match,
        storage,
    );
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

/// The q1 header's window floor (same fast-path rule as q0).
pub fn headerWindowBits(lgwin: u6) u6 {
    return @max(lgwin, 18);
}

/// The command-buffer bound for one q1 block: every main match consumes at
/// least `min_match + 1` bytes and pushes 3 commands, chained matches 2 per
/// `min_match`, and longer copies' extra command costs less per byte; plus
/// the final insert command. Sized conservatively for the given block and
/// minimum match length.
pub fn commandBufferLen(block_size: usize, min_match: u6) usize {
    return (3 * block_size) / (@as(usize, min_match) + 1) + 4;
}

fn runChunks(
    arena: *FragmentArena,
    storage: *Storage,
    source: []const u8,
    lgwin: u6,
    command_buf: []u32,
    literal_buf: []u8,
) EmitError!void {
    var table: [1 << 17]u32 = undefined;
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
        const table_size = fragment_common.hashTableSize(1, chunk_len);
        fragment_common.zeroTable(table[0..], table_size);
        try compressFragmentTwoPass(
            arena,
            chunk,
            is_last,
            command_buf,
            literal_buf,
            table[0..table_size],
            storage,
        );
        offset += chunk.len;
        if (is_last) break;
    }
    if (source.len == 0 or exact_multiple) {
        const table_size = fragment_common.hashTableSize(1, 0);
        fragment_common.zeroTable(table[0..], table_size);
        try compressFragmentTwoPass(
            arena,
            &.{},
            true,
            command_buf,
            literal_buf,
            table[0..table_size],
            storage,
        );
    }
}

/// The one-shot command buffer capacity: the worst block is 128 KiB with
/// min_match 6 (table bits 16/17); smaller blocks with min_match 4 are
/// bounded by 32 KiB (table bits <= 15).
pub const one_shot_command_capacity = 56180;
/// The one-shot literal buffer capacity: one 128-KiB block's inserts.
pub const one_shot_literal_capacity = 1 << 17;

/// One-shot q1: byte-identical to the pinned CLI's file form at `brotli -q 1`
/// (auto window, header window floor 18, 512-KiB read chunks and EOF
/// corner), over a count pass and a write pass.
pub fn compress(source: []const u8, target: []u8) error{BufferTooSmall}!usize {
    const lgwin = params.windowBitsFor(source.len);
    var command_buf: [one_shot_command_capacity]u32 = undefined;
    var literal_buf: [one_shot_literal_capacity]u8 = undefined;
    var count_arena: FragmentArena = undefined;
    var counter: Storage = .counting();
    runChunks(
        &count_arena,
        &counter,
        source,
        lgwin,
        command_buf[0..],
        literal_buf[0..],
    ) catch unreachable;
    assert(counter.pos % 8 == 0);
    const len = counter.pos / 8;
    if (len > target.len) return error.BufferTooSmall;
    fastmem.set(u8, target[0..len], 0);
    var arena: FragmentArena = undefined;
    var writer: Storage = .over(target[0..len]);
    runChunks(&arena, &writer, source, lgwin, command_buf[0..], literal_buf[0..]) catch unreachable;
    assert(writer.pos == counter.pos);
    return len;
}
