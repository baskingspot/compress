//! The q4-q9 meta-block emission (RFC 7932 §6, §7.3, §9.2, §10): the
//! context-map writer (MTF, zero-run RLE, IMTF), the trivial context map,
//! the block-switch entropy codes and block encoders, and
//! `BrotliStoreMetaBlock`'s header and data loop.
//!
//! Ported from google/brotli v1.2.1 `c/enc/brotli_bit_stream.c`,
//! `c/enc/block_encoder_inc.h`, `c/enc/entropy_encode.c`, and
//! `c/enc/command.h` (`THIRD_PARTY.md`).
//!
//! Format: docs/specs/rfc7932-brotli.txt. Attribution: THIRD_PARTY.md.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const fastmem = @import("fastmem");

const command = @import("command.zig");
const context_mod = @import("context.zig");
const bits_mod = @import("encode_bits.zig");
const BitWriter = bits_mod.BitWriter;
const EmitError = bits_mod.EmitError;
const blocks = @import("encode_blocks.zig");
const hasher = @import("encode_hasher.zig");
const hq = @import("encode_hq_blocks.zig");
const huffman = @import("encode_huffman.zig");
const match = @import("encode_match.zig");
const math = @import("encode_math.zig");

/// The reference's `BROTLI_MAX_CONTEXT_MAP_SYMBOLS` (256 + 16).
pub const max_context_map_symbols = 272;
/// The reference's `BROTLI_MAX_BLOCK_TYPE_SYMBOLS` (256 + 2).
pub const max_block_type_symbols = 258;
/// The reference's `BROTLI_NUM_BLOCK_LEN_SYMBOLS`.
pub const num_block_len_symbols = 26;
/// The literal context width (§7.1) and distance context width (§7.2).
pub const literal_context_bits = 6;
pub const distance_context_bits = 2;

/// §6's block-length prefix code table (`_kBrotliPrefixCodeRanges`).
pub const prefix_code_ranges = [num_block_len_symbols]struct { offset: u32, nbits: u5 }{
    .{ .offset = 1, .nbits = 2 },     .{ .offset = 5, .nbits = 2 },
    .{ .offset = 9, .nbits = 2 },     .{ .offset = 13, .nbits = 2 },
    .{ .offset = 17, .nbits = 3 },    .{ .offset = 25, .nbits = 3 },
    .{ .offset = 33, .nbits = 3 },    .{ .offset = 41, .nbits = 3 },
    .{ .offset = 49, .nbits = 4 },    .{ .offset = 65, .nbits = 4 },
    .{ .offset = 81, .nbits = 4 },    .{ .offset = 97, .nbits = 4 },
    .{ .offset = 113, .nbits = 5 },   .{ .offset = 145, .nbits = 5 },
    .{ .offset = 177, .nbits = 5 },   .{ .offset = 209, .nbits = 5 },
    .{ .offset = 241, .nbits = 6 },   .{ .offset = 305, .nbits = 6 },
    .{ .offset = 369, .nbits = 7 },   .{ .offset = 497, .nbits = 8 },
    .{ .offset = 753, .nbits = 9 },   .{ .offset = 1265, .nbits = 10 },
    .{ .offset = 2289, .nbits = 11 }, .{ .offset = 4337, .nbits = 12 },
    .{ .offset = 8433, .nbits = 13 }, .{ .offset = 16625, .nbits = 24 },
};

/// The persistent emission scratch: the tree pool, the §3.5 serialization
/// scratch, the per-histogram code tables, the context-map arena, and the
/// RLE symbol buffer.
pub const StoreScratch = struct {
    tree: []huffman.Node,
    emit: huffman.EmitScratch = undefined,
    literal_depths: []u8,
    literal_bits: []u16,
    command_depths: []u8,
    command_bits: []u16,
    distance_depths: []u8,
    distance_bits: []u16,
    rle_symbols: []u32,
    context_histogram: [max_context_map_symbols]u32 = undefined,
    context_depths: [max_context_map_symbols]u8 = undefined,
    context_bits: [max_context_map_symbols]u16 = undefined,

    pub fn init(allocator: Allocator) error{OutOfMemory}!StoreScratch {
        var self: StoreScratch = .{
            .tree = &.{},
            .literal_depths = &.{},
            .literal_bits = &.{},
            .command_depths = &.{},
            .command_bits = &.{},
            .distance_depths = &.{},
            .distance_bits = &.{},
            .rle_symbols = &.{},
        };
        errdefer self.deinit(allocator);
        self.tree = try allocator.alloc(huffman.Node, 2 * 704 + 1);
        self.literal_depths = try allocator.alloc(u8, 260 * 256);
        self.literal_bits = try allocator.alloc(u16, 260 * 256);
        self.command_depths = try allocator.alloc(u8, 257 * 704);
        self.command_bits = try allocator.alloc(u16, 257 * 704);
        self.distance_depths = try allocator.alloc(u8, 257 * 64);
        self.distance_bits = try allocator.alloc(u16, 257 * 64);
        self.rle_symbols = try allocator.alloc(u32, 256 * 64);
        return self;
    }

    pub fn deinit(self: *StoreScratch, allocator: Allocator) void {
        if (self.tree.len != 0) allocator.free(self.tree);
        if (self.literal_depths.len != 0) allocator.free(self.literal_depths);
        if (self.literal_bits.len != 0) allocator.free(self.literal_bits);
        if (self.command_depths.len != 0) allocator.free(self.command_depths);
        if (self.command_bits.len != 0) allocator.free(self.command_bits);
        if (self.distance_depths.len != 0) allocator.free(self.distance_depths);
        if (self.distance_bits.len != 0) allocator.free(self.distance_bits);
        if (self.rle_symbols.len != 0) allocator.free(self.rle_symbols);
        self.* = undefined;
    }
};

/// The q10/q11 emission scratch: the same tree pool and context-map arena as
/// the q4-q9 `StoreScratch`, with per-cluster tables sized for the clustered
/// literal/command/distance histograms (up to 256 trees per category and the
/// general distance alphabet up to 544 symbols). Allocated only at q10/q11.
pub const HqStoreScratch = struct {
    tree: []huffman.Node,
    emit: huffman.EmitScratch = undefined,
    literal_depths: []u8,
    literal_bits: []u16,
    command_depths: []u8,
    command_bits: []u16,
    distance_depths: []u8,
    distance_bits: []u16,
    rle_symbols: []u32,
    context_histogram: [max_context_map_symbols]u32 = undefined,
    context_depths: [max_context_map_symbols]u8 = undefined,
    context_bits: [max_context_map_symbols]u16 = undefined,

    pub fn init(allocator: Allocator) error{OutOfMemory}!HqStoreScratch {
        var self: HqStoreScratch = .{
            .tree = &.{},
            .literal_depths = &.{},
            .literal_bits = &.{},
            .command_depths = &.{},
            .command_bits = &.{},
            .distance_depths = &.{},
            .distance_bits = &.{},
            .rle_symbols = &.{},
        };
        errdefer self.deinit(allocator);
        self.tree = try allocator.alloc(huffman.Node, 2 * 704 + 1);
        self.literal_depths = try allocator.alloc(u8, 260 * 256);
        self.literal_bits = try allocator.alloc(u16, 260 * 256);
        self.command_depths = try allocator.alloc(u8, 257 * 704);
        self.command_bits = try allocator.alloc(u16, 257 * 704);
        self.distance_depths = try allocator.alloc(u8, 260 * 544);
        self.distance_bits = try allocator.alloc(u16, 260 * 544);
        self.rle_symbols = try allocator.alloc(u32, 256 * 64);
        return self;
    }

    pub fn deinit(self: *HqStoreScratch, allocator: Allocator) void {
        if (self.tree.len != 0) allocator.free(self.tree);
        if (self.literal_depths.len != 0) allocator.free(self.literal_depths);
        if (self.literal_bits.len != 0) allocator.free(self.literal_bits);
        if (self.command_depths.len != 0) allocator.free(self.command_depths);
        if (self.command_bits.len != 0) allocator.free(self.command_bits);
        if (self.distance_depths.len != 0) allocator.free(self.distance_depths);
        if (self.distance_bits.len != 0) allocator.free(self.distance_bits);
        if (self.rle_symbols.len != 0) allocator.free(self.rle_symbols);
        self.* = undefined;
    }
};

/// §6 — the block-length prefix code for a block length.
pub fn blockLengthPrefixCode(len: u32) usize {
    var code: usize = if (len >= 177) (if (len >= 753) 20 else 14) else (if (len >= 41) 7 else 0);
    while (code < num_block_len_symbols - 1 and len >= prefix_code_ranges[code + 1].offset) {
        code += 1;
    }
    return code;
}

/// §6 — the block-length prefix code and its extra bits.
pub fn getBlockLengthPrefixCode(len: u32) struct { code: usize, n_extra: u32, extra: u32 } {
    const code = blockLengthPrefixCode(len);
    return .{
        .code = code,
        .n_extra = prefix_code_ranges[code].nbits,
        .extra = len - prefix_code_ranges[code].offset,
    };
}

/// The reference's `StoreVarLenUint8`.
fn storeVarLenUint8(n: usize, w: *BitWriter) EmitError!void {
    if (n == 0) {
        try w.writeBits(0, 1);
    } else {
        const nbits = math.log2FloorNonZero(n);
        try w.writeBits(1, 1);
        try w.writeBits(nbits, 3);
        try w.writeBits(n - (@as(usize, 1) << @intCast(nbits)), @intCast(nbits));
    }
}

/// The reference's block-type code calculator: the symbol for the next type
/// against the last two types, updating that history.
const BlockTypeCodeCalculator = struct {
    last_type: usize = 1,
    second_last_type: usize = 0,

    pub fn init() BlockTypeCodeCalculator {
        return .{ .last_type = 1, .second_last_type = 0 };
    }

    pub fn next(self: *BlockTypeCodeCalculator, block_type: u8) usize {
        const type_code: usize = if (block_type == self.last_type + 1)
            1
        else if (block_type == self.second_last_type)
            0
        else
            @as(usize, block_type) + 2;
        self.second_last_type = self.last_type;
        self.last_type = block_type;
        return type_code;
    }
};

/// The reference's `BlockSplitCode`: the entropy codes of one category's
/// block switches.
const BlockSplitCode = struct {
    type_code_calculator: BlockTypeCodeCalculator = .init(),
    type_depths: [max_block_type_symbols]u8 = undefined,
    type_bits: [max_block_type_symbols]u16 = undefined,
    length_depths: [num_block_len_symbols]u8 = undefined,
    length_bits: [num_block_len_symbols]u16 = undefined,
};

/// The reference's `StoreBlockSwitch`: one block switch's type and length
/// (the first block omits the type symbol but still advances the
/// calculator).
fn storeBlockSwitch(
    code: *BlockSplitCode,
    block_len: u32,
    block_type: u8,
    is_first_block: bool,
    w: *BitWriter,
) EmitError!void {
    const typecode = code.type_code_calculator.next(block_type);
    if (!is_first_block) {
        try w.writeBits(code.type_bits[typecode], @intCast(code.type_depths[typecode]));
    }
    const p = getBlockLengthPrefixCode(block_len);
    try w.writeBits(code.length_bits[p.code], @intCast(code.length_depths[p.code]));
    try w.writeBits(p.extra, @intCast(p.n_extra));
}

/// The reference's `BuildAndStoreBlockSplitCode`: emit the block-count code
/// and, when there is more than one type, the type and length trees and the
/// first block's length.
fn buildAndStoreBlockSplitCode(
    comptime Scratch: type,
    types: []const u8,
    lengths: []const u32,
    num_blocks: usize,
    num_types: usize,
    scratch: *Scratch,
    code: *BlockSplitCode,
    w: *BitWriter,
) EmitError!void {
    var type_histo: [max_block_type_symbols]u32 = @splat(0);
    var length_histo: [num_block_len_symbols]u32 = @splat(0);
    var calc: BlockTypeCodeCalculator = .init();
    for (0..num_blocks) |i| {
        const type_code = calc.next(types[i]);
        if (i != 0) type_histo[type_code] += 1;
        length_histo[blockLengthPrefixCode(lengths[i])] += 1;
    }
    try storeVarLenUint8(num_types - 1, w);
    if (num_types > 1) {
        const type_alphabet: u16 = @intCast(num_types + 2);
        try huffman.buildAndStoreHuffmanTree(
            BitWriter,
            w,
            type_histo[0 .. num_types + 2],
            type_alphabet,
            scratch.tree,
            code.type_depths[0 .. num_types + 2],
            code.type_bits[0 .. num_types + 2],
            &scratch.emit,
        );
        try huffman.buildAndStoreHuffmanTree(
            BitWriter,
            w,
            length_histo[0..num_block_len_symbols],
            num_block_len_symbols,
            scratch.tree,
            code.length_depths[0..num_block_len_symbols],
            code.length_bits[0..num_block_len_symbols],
            &scratch.emit,
        );
        try storeBlockSwitch(code, lengths[0], types[0], true, w);
    }
}

/// The reference's `BlockEncoder`: tracks one block category's current
/// type, remaining length, and symbol codes.
const BlockEncoder = struct {
    histogram_length: usize,
    num_block_types: usize,
    block_types: []const u8,
    block_lengths: []const u32,
    num_blocks: usize,
    block_split_code: BlockSplitCode = .{},
    block_ix: usize = 0,
    block_len: usize = 0,
    entropy_ix: usize = 0,
    depths: []u8 = &.{},
    bits: []u16 = &.{},

    fn init(
        histogram_length: usize,
        num_block_types: usize,
        types: []const u8,
        lengths: []const u32,
        num_blocks: usize,
    ) BlockEncoder {
        return .{
            .histogram_length = histogram_length,
            .num_block_types = num_block_types,
            .block_types = types,
            .block_lengths = lengths,
            .num_blocks = num_blocks,
            .block_split_code = .{},
            .block_ix = 0,
            .block_len = if (num_blocks == 0) 0 else lengths[0],
            .entropy_ix = 0,
        };
    }

    fn buildAndStoreBlockSwitchEntropyCodes(
        self: *BlockEncoder,
        comptime Scratch: type,
        scratch: *Scratch,
        w: *BitWriter,
    ) EmitError!void {
        try buildAndStoreBlockSplitCode(
            Scratch,
            self.block_types,
            self.block_lengths,
            self.num_blocks,
            self.num_block_types,
            scratch,
            &self.block_split_code,
            w,
        );
    }

    fn buildAndStoreEntropyCodes(
        self: *BlockEncoder,
        histograms: []const u32,
        histograms_size: usize,
        alphabet_size: u16,
        depths: []u8,
        bits_table: []u16,
        scratch: *StoreScratch,
        w: *BitWriter,
    ) EmitError!void {
        const table_size = histograms_size * self.histogram_length;
        assert(table_size <= depths.len);
        assert(table_size <= bits_table.len);
        self.depths = depths[0..table_size];
        self.bits = bits_table[0..table_size];
        for (0..histograms_size) |i| {
            const ix = i * self.histogram_length;
            try huffman.buildAndStoreHuffmanTree(
                BitWriter,
                w,
                histograms[ix..][0..self.histogram_length],
                alphabet_size,
                scratch.tree,
                self.depths[ix..][0..self.histogram_length],
                self.bits[ix..][0..self.histogram_length],
                &scratch.emit,
            );
        }
    }

    /// The reference's `StoreSymbol`: one plain symbol under the current
    /// block type's tree.
    fn storeSymbol(self: *BlockEncoder, symbol: usize, w: *BitWriter) EmitError!void {
        if (self.block_len == 0) {
            self.block_ix += 1;
            const block_len = self.block_lengths[self.block_ix];
            const block_type = self.block_types[self.block_ix];
            self.block_len = block_len;
            self.entropy_ix = @as(usize, block_type) * self.histogram_length;
            try storeBlockSwitch(
                &self.block_split_code,
                block_len,
                block_type,
                false,
                w,
            );
        }
        self.block_len -= 1;
        const ix = self.entropy_ix + symbol;
        try w.writeBits(self.bits[ix], @intCast(self.depths[ix]));
    }

    /// The reference's `StoreSymbolWithContext`: one context-coded symbol.
    fn storeSymbolWithContext(
        self: *BlockEncoder,
        symbol: usize,
        ctx: usize,
        context_map: []const u32,
        context_bits: usize,
        w: *BitWriter,
    ) EmitError!void {
        if (self.block_len == 0) {
            self.block_ix += 1;
            const block_len = self.block_lengths[self.block_ix];
            const block_type = self.block_types[self.block_ix];
            self.block_len = block_len;
            self.entropy_ix = @as(usize, block_type) << @intCast(context_bits);
            try storeBlockSwitch(
                &self.block_split_code,
                block_len,
                block_type,
                false,
                w,
            );
        }
        self.block_len -= 1;
        const histo_ix: usize = @intCast(context_map[self.entropy_ix + ctx]);
        const ix = histo_ix * self.histogram_length + symbol;
        try w.writeBits(self.bits[ix], @intCast(self.depths[ix]));
    }
};

/// The reference's `EncodeContextMap`: `StoreVarLenUint8(num_clusters - 1)`,
/// then the MTF + zero-run RLE map under its own prefix code.
fn encodeContextMap(
    comptime Scratch: type,
    context_map: []const u32,
    num_clusters: usize,
    scratch: *Scratch,
    w: *BitWriter,
) EmitError!void {
    try storeVarLenUint8(num_clusters - 1, w);
    if (num_clusters == 1) return;
    const map_size = context_map.len;
    assert(map_size <= scratch.rle_symbols.len);
    const rle = scratch.rle_symbols[0..map_size];
    // MoveToFrontTransform.
    var max_value: u32 = 0;
    if (map_size != 0) {
        max_value = context_map[0];
        for (context_map[1..]) |value| {
            if (value > max_value) max_value = value;
        }
        var mtf: [256]u8 = undefined;
        for (0..max_value + 1) |i| mtf[i] = @intCast(i);
        const mtf_size = @as(usize, max_value) + 1;
        for (context_map, 0..) |value, i| {
            var index: usize = 0;
            while (index < mtf_size and mtf[index] != @as(u8, @truncate(value))) index += 1;
            assert(index < mtf_size);
            rle[i] = @intCast(index);
            const moved = mtf[index];
            var k = index;
            while (k != 0) : (k -= 1) mtf[k] = mtf[k - 1];
            mtf[0] = moved;
        }
    }
    var max_run_length_prefix: u32 = 6;
    var num_rle_symbols: usize = 0;
    // RunLengthCodeZeros, in place over rle[0..map_size].
    {
        var max_reps: u32 = 0;
        var i: usize = 0;
        while (i < map_size) {
            var reps: u32 = 0;
            while (i < map_size and rle[i] != 0) : (i += 1) {}
            while (i < map_size and rle[i] == 0) : (i += 1) reps += 1;
            max_reps = @max(reps, max_reps);
        }
        var max_prefix: u32 = if (max_reps > 0) math.log2FloorNonZero(max_reps) else 0;
        max_prefix = @min(max_prefix, max_run_length_prefix);
        max_run_length_prefix = max_prefix;
        var out_size: usize = 0;
        i = 0;
        while (i < map_size) {
            if (rle[i] != 0) {
                rle[out_size] = rle[i] + max_run_length_prefix;
                out_size += 1;
                i += 1;
            } else {
                var reps: u32 = 1;
                var k = i + 1;
                while (k < map_size and rle[k] == 0) : (k += 1) reps += 1;
                i += reps;
                while (reps != 0) {
                    if (reps < (@as(u32, 2) << @intCast(max_prefix))) {
                        const run_length_prefix = math.log2FloorNonZero(reps);
                        const extra_bits = reps - (@as(u32, 1) << @intCast(run_length_prefix));
                        rle[out_size] = run_length_prefix + (extra_bits << 9);
                        out_size += 1;
                        break;
                    } else {
                        const extra_bits = (@as(u32, 1) << @intCast(max_prefix)) - 1;
                        rle[out_size] = max_prefix + (extra_bits << 9);
                        reps -= (@as(u32, 2) << @intCast(max_prefix)) - 1;
                        out_size += 1;
                    }
                }
            }
        }
        num_rle_symbols = out_size;
    }
    const symbol_mask: u32 = (1 << 9) - 1;
    const alphabet_size = num_clusters + max_run_length_prefix;
    assert(alphabet_size <= max_context_map_symbols);
    fastmem.set(u32, scratch.context_histogram[0..alphabet_size], 0);
    for (rle[0..num_rle_symbols]) |symbol| {
        scratch.context_histogram[symbol & symbol_mask] += 1;
    }
    const use_rle = max_run_length_prefix > 0;
    try w.writeBits(@intFromBool(use_rle), 1);
    if (use_rle) try w.writeBits(max_run_length_prefix - 1, 4);
    try huffman.buildAndStoreHuffmanTree(
        BitWriter,
        w,
        scratch.context_histogram[0..alphabet_size],
        @intCast(alphabet_size),
        scratch.tree,
        scratch.context_depths[0..alphabet_size],
        scratch.context_bits[0..alphabet_size],
        &scratch.emit,
    );
    for (rle[0..num_rle_symbols]) |rle_symbol_full| {
        const rle_symbol = rle_symbol_full & symbol_mask;
        const extra_bits_val = rle_symbol_full >> 9;
        try w.writeBits(
            scratch.context_bits[rle_symbol],
            @intCast(scratch.context_depths[rle_symbol]),
        );
        if (rle_symbol > 0 and rle_symbol <= max_run_length_prefix) {
            try w.writeBits(extra_bits_val, @intCast(rle_symbol));
        }
    }
    try w.writeBits(1, 1); // use move-to-front
}

/// The reference's `StoreTrivialContextMap`: a map where each context maps
/// to its own block type's histogram, encoded with a fixed RLEMAX.
fn storeTrivialContextMap(
    comptime Scratch: type,
    num_types: usize,
    context_bits: usize,
    scratch: *Scratch,
    w: *BitWriter,
) EmitError!void {
    try storeVarLenUint8(num_types - 1, w);
    if (num_types > 1) {
        const repeat_code = context_bits - 1;
        const repeat_bits = (@as(u32, 1) << @intCast(repeat_code)) - 1;
        const alphabet_size = num_types + repeat_code;
        assert(alphabet_size <= max_context_map_symbols);
        fastmem.set(u32, scratch.context_histogram[0..alphabet_size], 0);
        try w.writeBits(1, 1);
        try w.writeBits(repeat_code - 1, 4);
        scratch.context_histogram[repeat_code] = @intCast(num_types);
        scratch.context_histogram[0] = 1;
        var i: usize = context_bits;
        while (i < alphabet_size) : (i += 1) scratch.context_histogram[i] = 1;
        try huffman.buildAndStoreHuffmanTree(
            BitWriter,
            w,
            scratch.context_histogram[0..alphabet_size],
            @intCast(alphabet_size),
            scratch.tree,
            scratch.context_depths[0..alphabet_size],
            scratch.context_bits[0..alphabet_size],
            &scratch.emit,
        );
        for (0..num_types) |type_index| {
            const code = if (type_index == 0) 0 else type_index + context_bits - 1;
            try w.writeBits(
                scratch.context_bits[code],
                @intCast(scratch.context_depths[code]),
            );
            try w.writeBits(
                scratch.context_bits[repeat_code],
                @intCast(scratch.context_depths[repeat_code]),
            );
            try w.writeBits(repeat_bits, @intCast(repeat_code));
        }
        try w.writeBits(1, 1); // IMTF
    }
}

/// The reference's `StoreCommandExtra`.
fn storeCommandExtra(w: *BitWriter, cmd: match.Command) EmitError!void {
    const copy_len_code = cmd.copy_len_code;
    const inscode = match.insertLengthCode(cmd.insert_len);
    const copycode = match.copyLengthCode(copy_len_code);
    const ins_extra_bits = match.insert_extra[inscode];
    const ins_extra_value = cmd.insert_len - match.insert_base[inscode];
    const copy_extra_value = copy_len_code - match.copy_base[copycode];
    const bits = (@as(u64, copy_extra_value) << @intCast(ins_extra_bits)) | ins_extra_value;
    try w.writeBits(bits, @intCast(@as(u32, ins_extra_bits) + match.copy_extra[copycode]));
}

/// §9.2 — `StoreCompressedMetaBlockHeader`.
fn storeCompressedHeader(w: *BitWriter, is_last: bool, length: usize) EmitError!void {
    try w.writeBits(@intFromBool(is_last), 1);
    if (is_last) try w.writeBits(0, 1);
    const mlen = bits_mod.encodeMlen(length);
    try w.writeBits(mlen.nibbles, 2);
    try w.writeBits(mlen.bits, mlen.nbits);
    if (!is_last) try w.writeBits(0, 1);
}

/// The reference's `BrotliStoreMetaBlock`: the split codes, the context
/// maps, the per-type entropy codes, and the data loop. `literal_context_mode`
/// is the 2-bit wire mode (UTF8 = 2 at q4-q9).
pub fn storeMetaBlock(
    window: hasher.Window,
    start_pos: usize,
    bytes: usize,
    prev_byte: u8,
    prev_byte2: u8,
    is_last: bool,
    literal_context_mode: u2,
    commands: []const match.Command,
    split: blocks.MetaBlockSplit,
    scratch: *StoreScratch,
    w: *BitWriter,
) EmitError!void {
    try storeCompressedHeader(w, is_last, bytes);
    var literal_enc: BlockEncoder = .init(
        256,
        split.literal_split.num_types,
        split.literal_split.types,
        split.literal_split.lengths,
        split.literal_split.num_blocks,
    );
    var command_enc: BlockEncoder = .init(
        704,
        split.command_split.num_types,
        split.command_split.types,
        split.command_split.lengths,
        split.command_split.num_blocks,
    );
    var distance_enc: BlockEncoder = .init(
        blocks.distance_alphabet,
        split.distance_split.num_types,
        split.distance_split.types,
        split.distance_split.lengths,
        split.distance_split.num_blocks,
    );
    try literal_enc.buildAndStoreBlockSwitchEntropyCodes(StoreScratch, scratch, w);
    try command_enc.buildAndStoreBlockSwitchEntropyCodes(StoreScratch, scratch, w);
    try distance_enc.buildAndStoreBlockSwitchEntropyCodes(StoreScratch, scratch, w);
    // NPOSTFIX 0 and NDIRECT 0 at q4-q9.
    try w.writeBits(0, 2);
    try w.writeBits(0, 4);
    for (0..split.literal_split.num_types) |_| {
        try w.writeBits(literal_context_mode, 2);
    }
    if (split.literal_context_map.len == 0) {
        try storeTrivialContextMap(
            StoreScratch,
            split.literal_histograms_size,
            literal_context_bits,
            scratch,
            w,
        );
    } else {
        try encodeContextMap(
            StoreScratch,
            split.literal_context_map,
            split.literal_histograms_size,
            scratch,
            w,
        );
    }
    try storeTrivialContextMap(
        StoreScratch,
        split.distance_histograms_size,
        distance_context_bits,
        scratch,
        w,
    );
    try literal_enc.buildAndStoreEntropyCodes(
        split.literal_histograms,
        split.literal_histograms_size,
        256,
        scratch.literal_depths,
        scratch.literal_bits,
        scratch,
        w,
    );
    try command_enc.buildAndStoreEntropyCodes(
        split.command_histograms,
        split.command_histograms_size,
        704,
        scratch.command_depths,
        scratch.command_bits,
        scratch,
        w,
    );
    try distance_enc.buildAndStoreEntropyCodes(
        split.distance_histograms,
        split.distance_histograms_size,
        blocks.distance_alphabet,
        scratch.distance_depths,
        scratch.distance_bits,
        scratch,
        w,
    );
    var pos = start_pos;
    var p1 = prev_byte;
    var p2 = prev_byte2;
    for (commands) |cmd| {
        try command_enc.storeSymbol(cmd.cmd_prefix, w);
        try storeCommandExtra(w, cmd);
        if (split.literal_context_map.len == 0) {
            var remaining = cmd.insert_len;
            while (remaining != 0) : (remaining -= 1) {
                try literal_enc.storeSymbol(window.get(pos), w);
                pos += 1;
            }
        } else {
            var remaining = cmd.insert_len;
            while (remaining != 0) : (remaining -= 1) {
                const ctx: usize = command.literalContext(.utf8, p1, p2);
                const literal = window.get(pos);
                try literal_enc.storeSymbolWithContext(
                    literal,
                    ctx,
                    split.literal_context_map,
                    literal_context_bits,
                    w,
                );
                p2 = p1;
                p1 = literal;
                pos += 1;
            }
        }
        pos += cmd.copy_len;
        if (cmd.copy_len != 0) {
            p2 = window.get(pos - 2);
            p1 = window.get(pos - 1);
            if (cmd.cmd_prefix >= 128) {
                const dist_code = cmd.dist_prefix & 0x3FF;
                const distnumextra = cmd.dist_prefix >> 10;
                const distextra = cmd.dist_extra;
                try distance_enc.storeSymbol(dist_code, w);
                try w.writeBits(distextra, @intCast(distnumextra));
            }
        }
    }
    if (is_last) try w.byteAlign();
}

/// The reference's `BrotliStoreMetaBlock` for the q10/q11 clustered
/// meta-block: the chosen `NPOSTFIX`/`NDIRECT`, one context mode per literal
/// block type, both clustered context maps, the clustered per-tree entropy
/// codes (with the general distance alphabet), and the context-selected
/// data loop (§6, §7.2, §7.3, §10).
pub fn storeMetaBlockHq(
    window: hasher.Window,
    start_pos: usize,
    bytes: usize,
    prev_byte: u8,
    prev_byte2: u8,
    is_last: bool,
    literal_context_mode: u2,
    commands: []const match.Command,
    split: hq.MetaBlockSplitHq,
    scratch: *HqStoreScratch,
    w: *BitWriter,
) EmitError!void {
    const dist = split.dist_params;
    const num_distance_symbols: usize = dist.alphabet_size_max;
    const num_effective: usize = dist.alphabet_size_limit;
    const ctx_mode: context_mod.Mode = if (literal_context_mode == 3) .signed else .utf8;

    try storeCompressedHeader(w, is_last, bytes);
    var literal_enc: BlockEncoder = .init(
        256,
        split.literal_split.num_types,
        split.literal_split.types,
        split.literal_split.lengths,
        split.literal_split.num_blocks,
    );
    var command_enc: BlockEncoder = .init(
        704,
        split.command_split.num_types,
        split.command_split.types,
        split.command_split.lengths,
        split.command_split.num_blocks,
    );
    var distance_enc: BlockEncoder = .init(
        num_effective,
        split.distance_split.num_types,
        split.distance_split.types,
        split.distance_split.lengths,
        split.distance_split.num_blocks,
    );
    try literal_enc.buildAndStoreBlockSwitchEntropyCodes(HqStoreScratch, scratch, w);
    try command_enc.buildAndStoreBlockSwitchEntropyCodes(HqStoreScratch, scratch, w);
    try distance_enc.buildAndStoreBlockSwitchEntropyCodes(HqStoreScratch, scratch, w);

    try w.writeBits(dist.distance_postfix_bits, 2);
    const ndirect_msb: u32 = @as(u32, dist.num_direct_distance_codes) >>
        dist.distance_postfix_bits;
    try w.writeBits(ndirect_msb, 4);
    for (0..split.literal_split.num_types) |_| {
        try w.writeBits(literal_context_mode, 2);
    }
    if (split.literal_context_map.len == 0) {
        try storeTrivialContextMap(
            HqStoreScratch,
            split.literal_histograms_size,
            literal_context_bits,
            scratch,
            w,
        );
    } else {
        try encodeContextMap(
            HqStoreScratch,
            split.literal_context_map,
            split.literal_histograms_size,
            scratch,
            w,
        );
    }
    if (split.distance_context_map.len == 0) {
        try storeTrivialContextMap(
            HqStoreScratch,
            split.distance_histograms_size,
            distance_context_bits,
            scratch,
            w,
        );
    } else {
        try encodeContextMap(
            HqStoreScratch,
            split.distance_context_map,
            split.distance_histograms_size,
            scratch,
            w,
        );
    }

    // Per-tree entropy codes.
    {
        const count = split.literal_histograms_size * 256;
        assert(count <= scratch.literal_depths.len);
        for (0..split.literal_histograms_size) |i| {
            const ix = i * 256;
            try huffman.buildAndStoreHuffmanTree(
                BitWriter,
                w,
                split.literal_histograms[i].data[0..256],
                256,
                scratch.tree,
                scratch.literal_depths[ix..][0..256],
                scratch.literal_bits[ix..][0..256],
                &scratch.emit,
            );
        }
        literal_enc.depths = scratch.literal_depths[0..count];
        literal_enc.bits = scratch.literal_bits[0..count];
    }
    {
        const count = split.command_histograms_size * 704;
        assert(count <= scratch.command_depths.len);
        for (0..split.command_histograms_size) |i| {
            const ix = i * 704;
            try huffman.buildAndStoreHuffmanTree(
                BitWriter,
                w,
                split.command_histograms[i].data[0..704],
                704,
                scratch.tree,
                scratch.command_depths[ix..][0..704],
                scratch.command_bits[ix..][0..704],
                &scratch.emit,
            );
        }
        command_enc.depths = scratch.command_depths[0..count];
        command_enc.bits = scratch.command_bits[0..count];
    }
    {
        const count = split.distance_histograms_size * num_effective;
        assert(count <= scratch.distance_depths.len);
        for (0..split.distance_histograms_size) |i| {
            const ix = i * num_effective;
            try huffman.buildAndStoreHuffmanTree(
                BitWriter,
                w,
                split.distance_histograms[i].data[0..num_effective],
                @intCast(num_distance_symbols),
                scratch.tree,
                scratch.distance_depths[ix..][0..num_effective],
                scratch.distance_bits[ix..][0..num_effective],
                &scratch.emit,
            );
        }
        distance_enc.depths = scratch.distance_depths[0..count];
        distance_enc.bits = scratch.distance_bits[0..count];
    }

    var pos = start_pos;
    var p1 = prev_byte;
    var p2 = prev_byte2;
    for (commands) |cmd| {
        try command_enc.storeSymbol(cmd.cmd_prefix, w);
        try storeCommandExtra(w, cmd);
        if (split.literal_context_map.len == 0) {
            var remaining = cmd.insert_len;
            while (remaining != 0) : (remaining -= 1) {
                try literal_enc.storeSymbol(window.get(pos), w);
                pos += 1;
            }
        } else {
            var remaining = cmd.insert_len;
            while (remaining != 0) : (remaining -= 1) {
                const ctx: usize = command.literalContext(ctx_mode, p1, p2);
                const literal = window.get(pos);
                try literal_enc.storeSymbolWithContext(
                    literal,
                    ctx,
                    split.literal_context_map,
                    literal_context_bits,
                    w,
                );
                p2 = p1;
                p1 = literal;
                pos += 1;
            }
        }
        pos += cmd.copy_len;
        if (cmd.copy_len != 0) {
            p2 = window.get(pos - 2);
            p1 = window.get(pos - 1);
            if (cmd.cmd_prefix >= 128) {
                const dist_code = cmd.dist_prefix & 0x3FF;
                const distnumextra = cmd.dist_prefix >> 10;
                const distextra = cmd.dist_extra;
                if (split.distance_context_map.len == 0) {
                    try distance_enc.storeSymbol(dist_code, w);
                } else {
                    const ctx: usize = match.commandDistanceContext(cmd);
                    try distance_enc.storeSymbolWithContext(
                        dist_code,
                        ctx,
                        split.distance_context_map,
                        distance_context_bits,
                        w,
                    );
                }
                try w.writeBits(distextra, @intCast(distnumextra));
            }
        }
    }
    if (is_last) try w.byteAlign();
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "§6's block-length prefix codes cover the table boundaries" {
    // The table's offsets: 1 -> code 0, 5 -> 1, 41 -> 7, 753 -> 20,
    // 16625 -> 25 (the 24-bit last code).
    try testing.expectEqual(@as(usize, 0), blockLengthPrefixCode(1));
    try testing.expectEqual(@as(usize, 1), blockLengthPrefixCode(5));
    try testing.expectEqual(@as(usize, 7), blockLengthPrefixCode(41));
    try testing.expectEqual(@as(usize, 20), blockLengthPrefixCode(753));
    try testing.expectEqual(@as(usize, 25), blockLengthPrefixCode(16625));
}
