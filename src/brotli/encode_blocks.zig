//! The q4-q9 greedy block splitter and histogram optimizer (RFC 7932 §6,
//! §7.3): the plain and context-aware greedy splitters, the meta-block
//! split description, the optimized histogram counts, and the RLE count
//! smoothing that `BrotliOptimizeHistograms` applies before tree building.
//!
//! Ported from google/brotli v1.2.1 `c/enc/metablock.c`,
//! `c/enc/metablock_inc.h`, and `c/enc/entropy_encode.c`
//! (`THIRD_PARTY.md`). The greedy splitter uses `BrotliBitsEntropy` only;
//! the HQ cluster path belongs to q10/q11 and is not ported.
//!
//! Format: docs/specs/rfc7932-brotli.txt.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const fastmem = @import("fastmem");

const command = @import("command.zig");
const context = @import("encode_context.zig");
const hasher = @import("encode_hasher.zig");
const match = @import("encode_match.zig");
const math = @import("encode_math.zig");
const bitsEntropy = math.bitsEntropy;

/// The reference's `BROTLI_MAX_NUMBER_OF_BLOCK_TYPES`.
pub const max_block_types = 256;
/// The reference's `BROTLI_MAX_STATIC_CONTEXTS`.
pub const max_static_contexts = context.max_static_contexts;
/// The distance alphabet at NPOSTFIX 0, NDIRECT 0 used by q4-q9.
pub const distance_alphabet = 64;

/// One block category's split: block types and lengths plus the type count.
pub const BlockSplit = struct {
    types: []const u8,
    lengths: []const u32,
    num_blocks: usize,
    num_types: usize,
};

/// One meta-block's split description, histograms, and context maps.
pub const MetaBlockSplit = struct {
    literal_split: BlockSplit,
    command_split: BlockSplit,
    distance_split: BlockSplit,
    /// Flattened literal histograms, `literal_histograms_size * 256` counts.
    literal_histograms: []u32,
    literal_histograms_size: usize,
    /// Flattened command histograms, `* 704` counts.
    command_histograms: []u32,
    command_histograms_size: usize,
    /// Flattened distance histograms, `* 64` counts.
    distance_histograms: []u32,
    distance_histograms_size: usize,
    /// Literal context map (empty = trivial context map).
    literal_context_map: []const u32,
};

/// The persistent buffers the greedy builder writes into. Allocated once
/// by the high-quality state; every slice is at least as large as the
/// reference's per-meta-block allocation bound for the stream's window.
pub const Buffers = struct {
    literal_histograms: []u32,
    command_histograms: []u32,
    distance_histograms: []u32,
    literal_types: []u8,
    literal_lengths: []u32,
    command_types: []u8,
    command_lengths: []u32,
    distance_types: []u8,
    distance_lengths: []u32,
    /// Scratch for one `FinishBlock`'s combined histograms.
    combined: []u32,
    /// Literal context map (`num_types * 64` entries).
    literal_context_map: []u32,

    pub fn init(
        allocator: Allocator,
        max_metablock: usize,
        max_commands: usize,
    ) error{OutOfMemory}!Buffers {
        var self: Buffers = .{
            .literal_histograms = &.{},
            .command_histograms = &.{},
            .distance_histograms = &.{},
            .literal_types = &.{},
            .literal_lengths = &.{},
            .command_types = &.{},
            .command_lengths = &.{},
            .distance_types = &.{},
            .distance_lengths = &.{},
            .combined = &.{},
            .literal_context_map = &.{},
        };
        errdefer self.deinit(allocator);
        self.literal_histograms = try allocator.alloc(u32, 260 * max_block_types);
        self.command_histograms = try allocator.alloc(u32, 257 * 704);
        self.distance_histograms = try allocator.alloc(u32, 257 * distance_alphabet);
        const max_lit_blocks = max_metablock / 512 + 2;
        const max_cmd_blocks = max_commands / 1024 + 2;
        const max_dist_blocks = max_commands / 512 + 2;
        self.literal_types = try allocator.alloc(u8, max_lit_blocks);
        self.literal_lengths = try allocator.alloc(u32, max_lit_blocks);
        self.command_types = try allocator.alloc(u8, max_cmd_blocks);
        self.command_lengths = try allocator.alloc(u32, max_cmd_blocks);
        self.distance_types = try allocator.alloc(u8, max_dist_blocks);
        self.distance_lengths = try allocator.alloc(u32, max_dist_blocks);
        const combined_len = @max(2 * max_static_contexts * 256, 2 * 704);
        self.combined = try allocator.alloc(u32, combined_len);
        self.literal_context_map = try allocator.alloc(u32, max_block_types * 64);
        return self;
    }

    pub fn deinit(self: *Buffers, allocator: Allocator) void {
        if (self.literal_histograms.len != 0) allocator.free(self.literal_histograms);
        if (self.command_histograms.len != 0) allocator.free(self.command_histograms);
        if (self.distance_histograms.len != 0) allocator.free(self.distance_histograms);
        if (self.literal_types.len != 0) allocator.free(self.literal_types);
        if (self.literal_lengths.len != 0) allocator.free(self.literal_lengths);
        if (self.command_types.len != 0) allocator.free(self.command_types);
        if (self.command_lengths.len != 0) allocator.free(self.command_lengths);
        if (self.distance_types.len != 0) allocator.free(self.distance_types);
        if (self.distance_lengths.len != 0) allocator.free(self.distance_lengths);
        if (self.combined.len != 0) allocator.free(self.combined);
        if (self.literal_context_map.len != 0) allocator.free(self.literal_context_map);
        self.* = undefined;
    }
};

/// The plain greedy splitter (the reference's `BlockSplitter` template for
/// literals, commands, and distances). Its histogram array is flattened:
/// histogram `i` is `histograms[i * alphabet_size ..][0..alphabet_size]`.
const PlainSplitter = struct {
    alphabet_size: usize,
    min_block_size: usize,
    split_threshold: f64,
    types: []u8,
    lengths: []u32,
    histograms: []u32,
    combined: []u32,
    histograms_size: usize,
    num_blocks: usize,
    num_types: usize,
    target_block_size: usize,
    block_size: usize,
    curr_histogram_ix: usize,
    last_histogram_ix: [2]usize,
    last_entropy: [2]f64,
    merge_last_count: usize,

    fn histogram(self: *PlainSplitter, ix: usize) []u32 {
        return self.histograms[ix * self.alphabet_size ..][0..self.alphabet_size];
    }

    fn combinedHistogram(self: *PlainSplitter, j: usize) []u32 {
        return self.combined[j * self.alphabet_size ..][0..self.alphabet_size];
    }

    fn clearHistogram(self: *PlainSplitter, ix: usize) void {
        fastmem.set(u32, self.histogram(ix), 0);
    }

    fn init(
        self: *PlainSplitter,
        alphabet_size: usize,
        min_block_size: usize,
        split_threshold: f64,
        num_symbols: usize,
        types: []u8,
        lengths: []u32,
        histograms: []u32,
        combined: []u32,
    ) void {
        const max_num_blocks = num_symbols / min_block_size + 1;
        const max_num_types = @min(max_num_blocks, max_block_types + 1);
        assert(max_num_blocks <= types.len);
        assert(max_num_blocks <= lengths.len);
        assert(max_num_types * alphabet_size <= histograms.len);
        assert(2 * alphabet_size <= combined.len);
        self.* = .{
            .alphabet_size = alphabet_size,
            .min_block_size = min_block_size,
            .split_threshold = split_threshold,
            .types = types,
            .lengths = lengths,
            .histograms = histograms,
            .combined = combined[0 .. 2 * alphabet_size],
            .histograms_size = max_num_types,
            .num_blocks = 0,
            .num_types = 0,
            .target_block_size = min_block_size,
            .block_size = 0,
            .curr_histogram_ix = 0,
            .last_histogram_ix = .{ 0, 0 },
            .last_entropy = .{ 0, 0 },
            .merge_last_count = 0,
        };
        self.clearHistogram(0);
    }

    fn addSymbol(self: *PlainSplitter, symbol: usize) void {
        assert(symbol < self.alphabet_size);
        self.histogram(self.curr_histogram_ix)[symbol] += 1;
        self.block_size += 1;
        if (self.block_size == self.target_block_size) self.finish(false);
    }

    fn finish(self: *PlainSplitter, is_final: bool) void {
        self.block_size = @max(self.block_size, self.min_block_size);
        if (self.num_blocks == 0) {
            // Create first block.
            self.lengths[0] = @intCast(self.block_size);
            self.types[0] = 0;
            self.last_entropy[0] = bitsEntropy(self.histogram(0));
            self.last_entropy[1] = self.last_entropy[0];
            self.num_blocks += 1;
            self.num_types += 1;
            self.curr_histogram_ix += 1;
            if (self.curr_histogram_ix < self.histograms_size) {
                self.clearHistogram(self.curr_histogram_ix);
            }
            self.block_size = 0;
        } else if (self.block_size > 0) {
            const entropy = bitsEntropy(self.histogram(self.curr_histogram_ix));
            var combined_entropy: [2]f64 = undefined;
            var diff: [2]f64 = undefined;
            for (0..2) |j| {
                const last_ix = self.last_histogram_ix[j];
                const combined = self.combinedHistogram(j);
                const current = self.histogram(self.curr_histogram_ix);
                const last = self.histogram(last_ix);
                for (0..self.alphabet_size) |k| combined[k] = current[k] + last[k];
                combined_entropy[j] = bitsEntropy(combined);
                diff[j] = combined_entropy[j] - entropy - self.last_entropy[j];
            }
            if (self.num_types < max_block_types and
                diff[0] > self.split_threshold and diff[1] > self.split_threshold)
            {
                // Create new block.
                self.lengths[self.num_blocks] = @intCast(self.block_size);
                self.types[self.num_blocks] = @intCast(self.num_types);
                self.last_histogram_ix[1] = self.last_histogram_ix[0];
                self.last_histogram_ix[0] = self.num_types;
                self.last_entropy[1] = self.last_entropy[0];
                self.last_entropy[0] = entropy;
                self.num_blocks += 1;
                self.num_types += 1;
                self.curr_histogram_ix += 1;
                if (self.curr_histogram_ix < self.histograms_size) {
                    self.clearHistogram(self.curr_histogram_ix);
                }
                self.block_size = 0;
                self.merge_last_count = 0;
                self.target_block_size = self.min_block_size;
            } else if (diff[1] < diff[0] - 20.0) {
                // Combine this block with second last block.
                self.lengths[self.num_blocks] = @intCast(self.block_size);
                self.types[self.num_blocks] = self.types[self.num_blocks - 2];
                const tmp = self.last_histogram_ix[0];
                self.last_histogram_ix[0] = self.last_histogram_ix[1];
                self.last_histogram_ix[1] = tmp;
                const target = self.histogram(self.last_histogram_ix[0]);
                fastmem.copy(u32, target, self.combinedHistogram(1));
                self.last_entropy[1] = self.last_entropy[0];
                self.last_entropy[0] = combined_entropy[1];
                self.num_blocks += 1;
                self.block_size = 0;
                self.clearHistogram(self.curr_histogram_ix);
                self.merge_last_count = 0;
                self.target_block_size = self.min_block_size;
            } else {
                // Combine this block with last block.
                self.lengths[self.num_blocks - 1] += @intCast(self.block_size);
                const target = self.histogram(self.last_histogram_ix[0]);
                fastmem.copy(u32, target, self.combinedHistogram(0));
                self.last_entropy[0] = combined_entropy[0];
                if (self.num_types == 1) self.last_entropy[1] = self.last_entropy[0];
                self.block_size = 0;
                self.clearHistogram(self.curr_histogram_ix);
                self.merge_last_count += 1;
                if (self.merge_last_count > 1) {
                    self.target_block_size += self.min_block_size;
                }
            }
        }
        if (is_final) {
            self.histograms_size = self.num_types;
        }
    }

    fn split(self: *const PlainSplitter) BlockSplit {
        return .{
            .types = self.types[0..self.num_blocks],
            .lengths = self.lengths[0..self.num_blocks],
            .num_blocks = self.num_blocks,
            .num_types = self.num_types,
        };
    }
};

/// The context-aware greedy literal splitter (the reference's
/// `ContextBlockSplitter`): one histogram per static context, merged as a
/// set across block types.
const ContextSplitter = struct {
    alphabet_size: usize,
    num_contexts: usize,
    max_block_types: usize,
    min_block_size: usize,
    split_threshold: f64,
    types: []u8,
    lengths: []u32,
    histograms: []u32,
    combined: []u32,
    histograms_size: usize,
    num_blocks: usize,
    num_types: usize,
    target_block_size: usize,
    block_size: usize,
    curr_histogram_ix: usize,
    last_histogram_ix: [2]usize,
    last_entropy: [2 * max_static_contexts]f64,
    merge_last_count: usize,

    fn histogram(self: *ContextSplitter, ix: usize) []u32 {
        return self.histograms[ix * self.alphabet_size ..][0..self.alphabet_size];
    }

    fn combinedHistogram(self: *ContextSplitter, jx: usize) []u32 {
        return self.combined[jx * self.alphabet_size ..][0..self.alphabet_size];
    }

    fn init(
        self: *ContextSplitter,
        alphabet_size: usize,
        num_contexts: usize,
        min_block_size: usize,
        split_threshold: f64,
        num_symbols: usize,
        types: []u8,
        lengths: []u32,
        histograms: []u32,
        combined: []u32,
    ) void {
        assert(num_contexts >= 2);
        assert(num_contexts <= max_static_contexts);
        const max_num_blocks = num_symbols / min_block_size + 1;
        const max_types = @min(max_num_blocks, max_block_types / num_contexts + 1);
        const combined_len = 2 * num_contexts * alphabet_size;
        assert(max_num_blocks <= types.len);
        assert(max_num_blocks <= lengths.len);
        assert(max_types * num_contexts * alphabet_size <= histograms.len);
        assert(combined_len <= combined.len);
        self.* = .{
            .alphabet_size = alphabet_size,
            .num_contexts = num_contexts,
            .max_block_types = max_block_types / num_contexts,
            .min_block_size = min_block_size,
            .split_threshold = split_threshold,
            .types = types,
            .lengths = lengths,
            .histograms = histograms,
            .combined = combined[0..combined_len],
            .histograms_size = max_types * num_contexts,
            .num_blocks = 0,
            .num_types = 0,
            .target_block_size = min_block_size,
            .block_size = 0,
            .curr_histogram_ix = 0,
            .last_histogram_ix = .{ 0, 0 },
            .last_entropy = @splat(0),
            .merge_last_count = 0,
        };
        for (0..num_contexts) |i| fastmem.set(u32, self.histogram(i), 0);
    }

    fn addSymbol(self: *ContextSplitter, symbol: usize, ctx: usize) void {
        self.histogram(self.curr_histogram_ix + ctx)[symbol] += 1;
        self.block_size += 1;
        if (self.block_size == self.target_block_size) self.finish(false);
    }

    fn finish(self: *ContextSplitter, is_final: bool) void {
        const num_contexts = self.num_contexts;
        self.block_size = @max(self.block_size, self.min_block_size);
        if (self.num_blocks == 0) {
            self.lengths[0] = @intCast(self.block_size);
            self.types[0] = 0;
            for (0..num_contexts) |i| {
                self.last_entropy[i] = bitsEntropy(self.histogram(i));
                self.last_entropy[num_contexts + i] = self.last_entropy[i];
            }
            self.num_blocks += 1;
            self.num_types += 1;
            self.curr_histogram_ix += num_contexts;
            if (self.curr_histogram_ix < self.histograms_size) {
                for (0..num_contexts) |i| {
                    fastmem.set(u32, self.histogram(self.curr_histogram_ix + i), 0);
                }
            }
            self.block_size = 0;
        } else if (self.block_size > 0) {
            var entropy: [max_static_contexts]f64 = @splat(0);
            var combined_entropy: [2 * max_static_contexts]f64 = @splat(0);
            var diff: [2]f64 = .{ 0, 0 };
            for (0..num_contexts) |i| {
                const curr_ix = self.curr_histogram_ix + i;
                entropy[i] = bitsEntropy(self.histogram(curr_ix));
                for (0..2) |j| {
                    const jx = j * num_contexts + i;
                    const last_ix = self.last_histogram_ix[j] + i;
                    const combined = self.combinedHistogram(jx);
                    const current = self.histogram(curr_ix);
                    const last = self.histogram(last_ix);
                    for (0..self.alphabet_size) |k| combined[k] = current[k] + last[k];
                    combined_entropy[jx] = bitsEntropy(combined);
                    diff[j] += combined_entropy[jx] - entropy[i] - self.last_entropy[jx];
                }
            }
            if (self.num_types < self.max_block_types and
                diff[0] > self.split_threshold and diff[1] > self.split_threshold)
            {
                self.lengths[self.num_blocks] = @intCast(self.block_size);
                self.types[self.num_blocks] = @intCast(self.num_types);
                self.last_histogram_ix[1] = self.last_histogram_ix[0];
                self.last_histogram_ix[0] = self.num_types * num_contexts;
                for (0..num_contexts) |i| {
                    self.last_entropy[num_contexts + i] = self.last_entropy[i];
                    self.last_entropy[i] = entropy[i];
                }
                self.num_blocks += 1;
                self.num_types += 1;
                self.curr_histogram_ix += num_contexts;
                if (self.curr_histogram_ix < self.histograms_size) {
                    for (0..num_contexts) |i| {
                        fastmem.set(u32, self.histogram(self.curr_histogram_ix + i), 0);
                    }
                }
                self.block_size = 0;
                self.merge_last_count = 0;
                self.target_block_size = self.min_block_size;
            } else if (diff[1] < diff[0] - 20.0) {
                self.lengths[self.num_blocks] = @intCast(self.block_size);
                self.types[self.num_blocks] = self.types[self.num_blocks - 2];
                const tmp = self.last_histogram_ix[0];
                self.last_histogram_ix[0] = self.last_histogram_ix[1];
                self.last_histogram_ix[1] = tmp;
                for (0..num_contexts) |i| {
                    const target = self.histogram(self.last_histogram_ix[0] + i);
                    fastmem.copy(u32, target, self.combinedHistogram(num_contexts + i));
                    self.last_entropy[num_contexts + i] = self.last_entropy[i];
                    self.last_entropy[i] = combined_entropy[num_contexts + i];
                    fastmem.set(u32, self.histogram(self.curr_histogram_ix + i), 0);
                }
                self.num_blocks += 1;
                self.block_size = 0;
                self.merge_last_count = 0;
                self.target_block_size = self.min_block_size;
            } else {
                self.lengths[self.num_blocks - 1] += @intCast(self.block_size);
                for (0..num_contexts) |i| {
                    const target = self.histogram(self.last_histogram_ix[0] + i);
                    fastmem.copy(u32, target, self.combinedHistogram(i));
                    self.last_entropy[i] = combined_entropy[i];
                    if (self.num_types == 1) {
                        self.last_entropy[num_contexts + i] = self.last_entropy[i];
                    }
                    fastmem.set(u32, self.histogram(self.curr_histogram_ix + i), 0);
                }
                self.block_size = 0;
                self.merge_last_count += 1;
                if (self.merge_last_count > 1) {
                    self.target_block_size += self.min_block_size;
                }
            }
        }
        if (is_final) {
            self.histograms_size = self.num_types * num_contexts;
        }
    }

    fn split(self: *const ContextSplitter) BlockSplit {
        return .{
            .types = self.types[0..self.num_blocks],
            .lengths = self.lengths[0..self.num_blocks],
            .num_blocks = self.num_blocks,
            .num_types = self.num_types,
        };
    }
};

/// The reference's `BrotliBuildMetaBlockGreedy`: split the commands and
/// their literals into block types and build the per-type histograms. At
/// `num_contexts > 1` the literal splitter tracks one histogram per static
/// context and the static map is replicated per block type.
pub fn buildMetaBlockGreedy(
    window: hasher.Window,
    start_pos: usize,
    prev_byte: u8,
    prev_byte2: u8,
    decision: context.Decision,
    commands: []const match.Command,
    buffers: *Buffers,
) MetaBlockSplit {
    const num_contexts: usize = decision.num_contexts;
    var num_literals: usize = 0;
    for (commands) |cmd| num_literals += cmd.insert_len;
    var literal_plain: PlainSplitter = undefined;
    var literal_ctx: ContextSplitter = undefined;
    if (num_contexts == 1) {
        literal_plain.init(
            256,
            512,
            400.0,
            num_literals,
            buffers.literal_types,
            buffers.literal_lengths,
            buffers.literal_histograms,
            buffers.combined,
        );
    } else {
        literal_ctx.init(
            256,
            num_contexts,
            512,
            400.0,
            num_literals,
            buffers.literal_types,
            buffers.literal_lengths,
            buffers.literal_histograms,
            buffers.combined,
        );
    }
    var command_splitter: PlainSplitter = undefined;
    command_splitter.init(
        704,
        1024,
        500.0,
        commands.len,
        buffers.command_types,
        buffers.command_lengths,
        buffers.command_histograms,
        buffers.combined,
    );
    var distance_splitter: PlainSplitter = undefined;
    distance_splitter.init(
        distance_alphabet,
        512,
        100.0,
        commands.len,
        buffers.distance_types,
        buffers.distance_lengths,
        buffers.distance_histograms,
        buffers.combined,
    );
    var pos = start_pos;
    var p1 = prev_byte;
    var p2 = prev_byte2;
    for (commands) |cmd| {
        command_splitter.addSymbol(cmd.cmd_prefix);
        var remaining = cmd.insert_len;
        while (remaining != 0) : (remaining -= 1) {
            const literal = window.get(pos);
            if (num_contexts == 1) {
                literal_plain.addSymbol(literal);
            } else {
                const ctx: usize = command.literalContext(.utf8, p1, p2);
                const static_map = decision.map.?;
                literal_ctx.addSymbol(literal, static_map[ctx]);
            }
            p2 = p1;
            p1 = literal;
            pos += 1;
        }
        pos += cmd.copy_len;
        if (cmd.copy_len != 0) {
            p2 = window.get(pos - 2);
            p1 = window.get(pos - 1);
            if (cmd.cmd_prefix >= 128) {
                distance_splitter.addSymbol(cmd.dist_prefix & 0x3FF);
            }
        }
    }
    var literal_split: BlockSplit = undefined;
    var literal_histograms_size: usize = undefined;
    if (num_contexts == 1) {
        literal_plain.finish(true);
        literal_split = literal_plain.split();
        literal_histograms_size = literal_plain.histograms_size;
    } else {
        literal_ctx.finish(true);
        literal_split = literal_ctx.split();
        literal_histograms_size = literal_ctx.histograms_size;
    }
    command_splitter.finish(true);
    distance_splitter.finish(true);
    var literal_context_map: []const u32 = &.{};
    if (num_contexts > 1) {
        const map_len = literal_split.num_types * 64;
        context.mapStaticContexts(
            literal_split.num_types,
            num_contexts,
            decision.map.?,
            buffers.literal_context_map[0..map_len],
        );
        literal_context_map = buffers.literal_context_map[0..map_len];
    }
    const lit_count = literal_histograms_size;
    const cmd_count = command_splitter.histograms_size;
    const dist_count = distance_splitter.histograms_size;
    const lit_histo = buffers.literal_histograms[0 .. lit_count * 256];
    const cmd_histo = buffers.command_histograms[0 .. cmd_count * 704];
    const dist_histo = buffers.distance_histograms[0 .. dist_count * distance_alphabet];
    return .{
        .literal_split = literal_split,
        .command_split = command_splitter.split(),
        .distance_split = distance_splitter.split(),
        .literal_histograms = lit_histo,
        .literal_histograms_size = lit_count,
        .command_histograms = cmd_histo,
        .command_histograms_size = cmd_count,
        .distance_histograms = dist_histo,
        .distance_histograms_size = dist_count,
        .literal_context_map = literal_context_map,
    };
}

/// The reference's `BrotliOptimizeHuffmanCountsForRle`: smooth a
/// histogram's counts so the depth sequence run-length-codes better. The
/// arithmetic is the reference's 24.8 fixed-point form, with the C
/// `uint32_t` width on the 256-multiply.
pub fn optimizeHuffmanCountsForRle(length_in: usize, counts: []u32, good_for_rle: []u8) void {
    var length = length_in;
    const streak_limit: usize = 1240;
    var nonzero_count: usize = 0;
    for (0..length) |i| {
        if (counts[i] != 0) nonzero_count += 1;
    }
    if (nonzero_count < 16) return;
    while (length != 0 and counts[length - 1] == 0) length -= 1;
    if (length == 0) return;
    {
        var nonzeros: usize = 0;
        var smallest_nonzero: u32 = 1 << 30;
        for (0..length) |i| {
            if (counts[i] != 0) {
                nonzeros += 1;
                if (smallest_nonzero > counts[i]) smallest_nonzero = counts[i];
            }
        }
        if (nonzeros < 5) return;
        if (smallest_nonzero < 4) {
            const zeros = length - nonzeros;
            if (zeros < 6) {
                var i: usize = 1;
                while (i + 1 < length) : (i += 1) {
                    if (counts[i - 1] != 0 and counts[i] == 0 and counts[i + 1] != 0) {
                        counts[i] = 1;
                    }
                }
            }
        }
        if (nonzeros < 28) return;
    }
    fastmem.set(u8, good_for_rle[0..length], 0);
    {
        var symbol = counts[0];
        var step: usize = 0;
        var i: usize = 0;
        while (i <= length) : (i += 1) {
            if (i == length or counts[i] != symbol) {
                if ((symbol == 0 and step >= 5) or (symbol != 0 and step >= 7)) {
                    for (0..step) |k| good_for_rle[i - k - 1] = 1;
                }
                step = 1;
                if (i != length) symbol = counts[i];
            } else {
                step += 1;
            }
        }
    }
    var stride: usize = 0;
    var limit: usize = 256 *% (counts[0] +% counts[1] +% counts[2]) / 3 + 420;
    var sum: usize = 0;
    var i: usize = 0;
    while (i <= length) : (i += 1) {
        const ends = i == length or good_for_rle[i] != 0 or
            (i != 0 and good_for_rle[i - 1] != 0) or
            (@as(usize, 256 *% counts[i]) -% limit +% streak_limit >= 2 * streak_limit);
        if (ends) {
            if (stride >= 4 or (stride >= 3 and sum == 0)) {
                var count = (sum + stride / 2) / stride;
                if (count == 0) count = 1;
                if (sum == 0) count = 0;
                for (0..stride) |k| counts[i - k - 1] = @truncate(count);
            }
            stride = 0;
            sum = 0;
            if (i < length - 2) {
                limit = @as(usize, 256 *% (counts[i] +% counts[i + 1] +% counts[i + 2])) / 3 + 420;
            } else if (i < length) {
                limit = @as(usize, 256 *% counts[i]);
            } else {
                limit = 0;
            }
        }
        stride += 1;
        if (i != length) {
            sum += counts[i];
            if (stride >= 4) limit = (256 *% sum +% stride / 2) / stride;
            if (stride == 4) limit += 120;
        }
    }
}

/// The reference's `BrotliOptimizeHistograms`: smooth every histogram's
/// counts before tree construction. `num_distance_codes` is the effective
/// distance alphabet (64 at NPOSTFIX 0, NDIRECT 0).
pub fn optimizeHistograms(split: *MetaBlockSplit) void {
    var good_for_rle: [704]u8 = undefined;
    var i: usize = 0;
    while (i < split.literal_histograms_size) : (i += 1) {
        optimizeHuffmanCountsForRle(
            256,
            split.literal_histograms[i * 256 ..][0..256],
            &good_for_rle,
        );
    }
    i = 0;
    while (i < split.command_histograms_size) : (i += 1) {
        optimizeHuffmanCountsForRle(
            704,
            split.command_histograms[i * 704 ..][0..704],
            &good_for_rle,
        );
    }
    i = 0;
    while (i < split.distance_histograms_size) : (i += 1) {
        optimizeHuffmanCountsForRle(
            distance_alphabet,
            split.distance_histograms[i * distance_alphabet ..][0..distance_alphabet],
            &good_for_rle,
        );
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "the RLE optimizer leaves small histograms untouched" {
    var counts: [256]u32 = @splat(0);
    for (0..20) |i| counts[i] = @intCast(i + 1);
    var good: [704]u8 = undefined;
    const before = counts;
    optimizeHuffmanCountsForRle(256, &counts, &good);
    // Fewer than 28 nonzero counts: the early return leaves them alone.
    try testing.expectEqualSlices(u32, &before, &counts);
}

test "the RLE optimizer flattens a long stride" {
    var counts: [256]u32 = @splat(0);
    for (0..40) |i| counts[i] = @intCast(i + 1);
    var good: [704]u8 = undefined;
    optimizeHuffmanCountsForRle(256, &counts, &good);
    // The stride replacement changes at least one count.
    try testing.expect(counts[0] != 1 or counts[10] != 11);
}
