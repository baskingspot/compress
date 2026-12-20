//! The q4-q9 encoder driver: the reference's greedy matcher over the
//! block-splitting stack (`BrotliCreateBackwardReferences`,
//! `BrotliBuildMetaBlockGreedy`, `BrotliOptimizeHistograms`, and
//! `BrotliStoreMetaBlock`), parameterized by the quality's `lgblock`,
//! `lgwin`, and `size_hint`. The one-shot runs it over the input slice; the
//! streaming `Writer` runs it over a ring allocated at setup.
//!
//! Ported from google/brotli v1.2.1 `c/enc/encode.c` (`EncodeData`,
//! `WriteMetaBlockInternal`, `ExtendLastCommand`, `ShouldCompress`),
//! `c/enc/backward_references_inc.h`, `c/enc/quality.h`, and
//! `c/enc/metablock.c` (`THIRD_PARTY.md`).
//!
//! Format: docs/specs/rfc7932-brotli.txt. Attribution: THIRD_PARTY.md.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const fastmem = @import("fastmem");

const bits_mod = @import("encode_bits.zig");
const BitWriter = bits_mod.BitWriter;
const EmitError = bits_mod.EmitError;
const bitstream = @import("encode_bitstream.zig");
const blocks = @import("encode_blocks.zig");
const context = @import("encode_context.zig");
const dict = @import("encode_dict.zig");
const hasher_mod = @import("encode_hasher.zig");
const Hasher = hasher_mod.Hasher;
const Window = hasher_mod.Window;
const hq_blocks = @import("encode_hq_blocks.zig");
const match = @import("encode_match.zig");
const math = @import("encode_math.zig");
const params = @import("encode_params.zig");
const zopfli = @import("encode_zopfli.zig");

/// The high-quality driver's errors: the emission's names plus the q10/q11
/// working-allocation failure.
pub const HighError = EmitError || error{OutOfMemory};

/// The reference's `BROTLI_MAX_DISTANCE` at NPOSTFIX 0, NDIRECT 0.
const max_dictionary_distance = 0x3FFFFFC;

/// The q4-q9 encoder's setup state. Every heap allocation comes from
/// `allocator` and is released by `deinit`.
pub const HighState = struct {
    allocator: Allocator,
    quality: u4,
    lgwin: u6,
    lgblock: u6,
    size_hint: usize,
    input_block_size: usize,
    max_metablock_size: usize,
    window: Window,
    ring: []u8,
    ring_mask: usize,
    hasher: Hasher,
    commands_buf: []match.Command,
    commands: match.Commands,
    split_buffers: blocks.Buffers,
    store_scratch: bitstream.StoreScratch,
    hq_scratch: ?bitstream.HqStoreScratch,
    writer: BitWriter,
    dist_cache: [16]i32,
    saved_dist_cache: [4]i32,
    input_pos: usize,
    last_processed_pos: usize,
    last_flush_pos: usize,
    prev_byte: u8,
    prev_byte2: u8,

    /// Allocate the q4-q9 setup state. `mode` chooses the one-shot's flat
    /// input slice or the streaming writer's ring (`rb_bits` is
    /// `1 + max(lgwin, lgblock)`, the reference's `ComputeRbBits`).
    pub fn init(
        allocator: Allocator,
        quality: u4,
        lgwin: u6,
        size_hint: usize,
        writer: BitWriter,
        mode: union(enum) { flat: []const u8, ring: void },
    ) error{OutOfMemory}!HighState {
        const lgblock = params.computeLgBlock(quality, lgwin);
        const max_metablock = params.maxMetablockSizeFor(lgwin, lgblock);
        const input_block = params.inputBlockSize(lgblock);
        const max_commands = max_metablock / 8 + input_block / 2 + input_block / 4 + 32;
        var self: HighState = .{
            .allocator = allocator,
            .quality = quality,
            .lgwin = lgwin,
            .lgblock = lgblock,
            .size_hint = size_hint,
            .input_block_size = input_block,
            .max_metablock_size = max_metablock,
            .window = .{ .bytes = &.{}, .mask = std.math.maxInt(usize), .block_end = 0 },
            .ring = &.{},
            .ring_mask = 0,
            .hasher = undefined,
            .commands_buf = &.{},
            .commands = undefined,
            .split_buffers = undefined,
            .store_scratch = undefined,
            .hq_scratch = null,
            .writer = writer,
            .dist_cache = @splat(0),
            .saved_dist_cache = .{ 4, 11, 15, 16 },
            .input_pos = 0,
            .last_processed_pos = 0,
            .last_flush_pos = 0,
            .prev_byte = 0,
            .prev_byte2 = 0,
        };
        self.dist_cache[0] = 4;
        self.dist_cache[1] = 11;
        self.dist_cache[2] = 15;
        self.dist_cache[3] = 16;
        // A field-by-field errdefer is simplest: track initialization with
        // an explicit flag so a partial failure frees only what exists.
        var has_hasher = false;
        var has_commands = false;
        var has_buffers = false;
        var has_scratch = false;
        var has_hq = false;
        errdefer {
            if (has_hq) {
                if (self.hq_scratch) |*s| s.deinit(allocator);
            }
            if (has_scratch) self.store_scratch.deinit(allocator);
            if (has_buffers) self.split_buffers.deinit(allocator);
            if (has_commands) allocator.free(self.commands_buf);
            if (has_hasher) self.hasher.deinit();
            if (self.ring.len != 0) allocator.free(self.ring);
        }
        const one_shot_input: ?usize = switch (mode) {
            .flat => |source| if (source.len <= input_block) source.len else null,
            .ring => null,
        };
        const spec = params.chooseHasher(quality, lgwin, size_hint);
        self.hasher = try Hasher.init(allocator, spec, quality, lgwin, one_shot_input);
        has_hasher = true;
        self.commands_buf = try allocator.alloc(match.Command, max_commands);
        has_commands = true;
        self.commands = .init(self.commands_buf);
        self.split_buffers = try blocks.Buffers.init(allocator, max_metablock, max_commands);
        has_buffers = true;
        self.store_scratch = try bitstream.StoreScratch.init(allocator);
        has_scratch = true;
        if (quality >= 10) {
            self.hq_scratch = try bitstream.HqStoreScratch.init(allocator);
            has_hq = true;
        }
        switch (mode) {
            .flat => |source| {
                self.window = .{
                    .bytes = source,
                    .mask = std.math.maxInt(usize),
                    .block_end = 0,
                };
            },
            .ring => {
                const rb_bits: u6 = @intCast(1 + @max(@as(usize, lgwin), @as(usize, lgblock)));
                const ring_size = @as(usize, 1) << @intCast(rb_bits);
                self.ring = try allocator.alloc(u8, ring_size);
                fastmem.set(u8, self.ring, 0);
                self.ring_mask = ring_size - 1;
                self.window = .{
                    .bytes = self.ring,
                    .mask = self.ring_mask,
                    .block_end = 0,
                };
            },
        }
        return self;
    }

    /// Release every allocation.
    pub fn deinit(self: *HighState) void {
        const allocator = self.allocator;
        if (self.hq_scratch) |*s| s.deinit(allocator);
        self.store_scratch.deinit(allocator);
        self.split_buffers.deinit(allocator);
        allocator.free(self.commands_buf);
        self.hasher.deinit();
        if (self.ring.len != 0) allocator.free(self.ring);
        self.* = undefined;
    }

    /// Copy an input chunk into the streaming ring at the next absolute
    /// position. Only valid for a ring-mode state.
    pub fn copyChunk(self: *HighState, chunk: []const u8) void {
        assert(self.ring.len != 0);
        const index = self.input_pos & self.ring_mask;
        const first = @min(chunk.len, self.ring.len - index);
        fastmem.copy(u8, self.ring[index..][0..first], chunk[0..first]);
        if (first < chunk.len) {
            fastmem.copy(u8, self.ring[0..][0 .. chunk.len - first], chunk[first..]);
        }
    }

    /// The reference's `RemainingInputBlockSize`.
    fn remainingInputBlock(self: *const HighState) usize {
        const delta = self.input_pos - self.last_processed_pos;
        if (delta >= self.input_block_size) return 0;
        return self.input_block_size - delta;
    }

    /// Feed `len` bytes now visible at `input_pos` and run `EncodeData` when
    /// a full input block arrived, the caller forced a flush, or this is the
    /// stream end.
    pub fn feed(self: *HighState, len: usize, is_last: bool, force_flush: bool) HighError!void {
        self.input_pos += len;
        self.window.block_end = self.input_pos;
        if (is_last or force_flush or self.remainingInputBlock() == 0) {
            try self.encodeData(is_last, force_flush);
        }
    }

    /// The one-shot's CLI-file-form chunk walk (the 512-KiB read loop's EOF
    /// corner, like the q0-q3 driver).
    pub fn run(self: *HighState, total: usize) HighError!void {
        const cli_read_buffer = 1 << 19;
        const final_chunk_is_last = total == 0 or total % cli_read_buffer != 0;
        var pos: usize = 0;
        while (true) {
            const room = self.remainingInputBlock();
            assert(room != 0);
            const copy = @min(room, total - pos);
            pos += copy;
            try self.feed(copy, final_chunk_is_last and pos == total, false);
            if (pos == total) break;
        }
        if (!final_chunk_is_last) try self.feed(0, true, false);
    }

    /// The reference's `EncodeData`.
    fn encodeData(self: *HighState, is_last: bool, force_flush: bool) HighError!void {
        const bytes = self.input_pos - self.last_processed_pos;
        if (bytes == 0 and self.input_pos == 0) {
            if (is_last) try self.emitEmpty();
            return;
        }
        if (bytes != 0) {
            self.hasher.stitch(self.window, self.last_processed_pos, bytes);
            var position = self.last_processed_pos;
            var remaining = bytes;
            if (self.commands.len != 0 and self.commands.last_insert_len == 0) {
                self.extendLastCommand(&remaining, &position);
            }
            if (self.quality >= 10) {
                try self.findOptimalReferences(position, remaining);
            } else {
                self.findReferences(position, remaining);
            }
        }
        const max_length = self.max_metablock_size;
        const max_literals = max_length / 8;
        const max_commands = max_length / 8;
        const processed_bytes = self.input_pos - self.last_flush_pos;
        const next_input_fits = processed_bytes + self.input_block_size <= max_length;
        if (!is_last and !force_flush and next_input_fits and
            self.commands.literals < max_literals and self.commands.len < max_commands)
        {
            self.last_processed_pos = self.input_pos;
            return;
        }
        if (self.commands.last_insert_len > 0) {
            assert(self.commands.len < self.commands.buffer.len);
            match.initInsertCommand(
                self.commands.last_insert_len,
                &self.commands.buffer[self.commands.len],
            );
            self.commands.len += 1;
            self.commands.literals += self.commands.last_insert_len;
            self.commands.last_insert_len = 0;
        }
        if (!is_last and self.input_pos == self.last_flush_pos) return;
        const metablock_size = self.input_pos - self.last_flush_pos;
        try self.writeMetaBlock(metablock_size, is_last);
        self.last_flush_pos = self.input_pos;
        self.last_processed_pos = self.input_pos;
        self.commands.reset();
        self.saved_dist_cache = self.dist_cache[0..4].*;
        if (self.last_flush_pos > 0) {
            self.prev_byte = self.window.get(self.last_flush_pos - 1);
        }
        if (self.last_flush_pos > 1) {
            self.prev_byte2 = self.window.get(self.last_flush_pos - 2);
        }
    }

    /// The reference's `ComputeDistanceCode` at NPOSTFIX 0, NDIRECT 0.
    fn computeDistanceCode(distance: usize, max_distance: usize, cache: *const [16]i32) usize {
        if (distance <= max_distance) {
            const distance_plus_3 = distance + 3;
            const offset0 = distance_plus_3 -% @as(usize, @bitCast(@as(isize, cache[0])));
            const offset1 = distance_plus_3 -% @as(usize, @bitCast(@as(isize, cache[1])));
            if (distance == @as(usize, @intCast(cache[0]))) return 0;
            if (distance == @as(usize, @intCast(cache[1]))) return 1;
            if (offset0 < 7) return (@as(u32, 0x9750468) >> @intCast(4 * offset0)) & 0xF;
            if (offset1 < 7) return (@as(u32, 0xFDB1ACE) >> @intCast(4 * offset1)) & 0xF;
            if (distance == @as(usize, @intCast(cache[2]))) return 2;
            if (distance == @as(usize, @intCast(cache[3]))) return 3;
        }
        return distance + 16 - 1;
    }

    /// The reference's `CommandRestoreDistanceCode` at NPOSTFIX 0,
    /// NDIRECT 0.
    fn restoreDistanceCode(cmd: match.Command) usize {
        const dcode = cmd.dist_prefix & 0x3FF;
        if (dcode < 16) return dcode;
        const nbits = cmd.dist_prefix >> 10;
        const hcode = dcode - 16;
        const offset = ((@as(u32, 2) + (hcode & 1)) << @intCast(nbits)) - 4;
        return offset + cmd.dist_extra + 16;
    }

    /// The reference's `ExtendLastCommand`: continue the pending copy into
    /// the new input across a block boundary.
    fn extendLastCommand(self: *HighState, bytes: *usize, position: *usize) void {
        const last = &self.commands.buffer[self.commands.len - 1];
        const max_backward_distance: u64 = (@as(u64, 1) << self.lgwin) - 16;
        const last_copy_len: u64 = last.copy_len;
        const last_processed_pos = self.last_processed_pos -% last_copy_len;
        const max_distance = @min(last_processed_pos, max_backward_distance);
        const cmd_dist: u64 = @intCast(self.dist_cache[0]);
        const distance_code = restoreDistanceCode(last.*);
        if (distance_code < 16 or distance_code - 15 == cmd_dist) {
            if (cmd_dist <= max_distance) {
                const distance: usize = @intCast(cmd_dist);
                while (bytes.* != 0 and
                    self.window.get(position.*) == self.window.get(position.* - distance))
                {
                    last.copy_len += 1;
                    last.copy_len_code += 1;
                    bytes.* -= 1;
                    position.* += 1;
                }
            }
            last.cmd_prefix = match.lengthCode(
                last.insert_len,
                last.copy_len_code,
                (last.dist_prefix & 0x3FF) == 0,
            );
        }
    }

    /// The reference's `BrotliCreateBackwardReferences` with the q4-q9
    /// hasher, lazy lookahead, distance cache, sparse-search heuristic, and
    /// dictionary search.
    fn findReferences(self: *HighState, position_in: usize, num_bytes: usize) void {
        const window = self.window;
        const max_backward_limit = (@as(usize, 1) << @intCast(self.lgwin)) - 16;
        var position = position_in;
        const pos_end = position + num_bytes;
        const lookahead = self.hasher.storeLookahead();
        const store_end = if (num_bytes >= lookahead)
            position + num_bytes - lookahead + 1
        else
            position;
        const spree = params.spreeLength(self.quality);
        var apply_random_heuristics = position + spree;
        var insert_length = self.commands.last_insert_len;
        const min_score = math.score_base + 100;
        self.hasher.prepareDistanceCache(&self.dist_cache);
        while (position + self.hasher.hashTypeLength() < pos_end) {
            var max_length = pos_end - position;
            var max_distance = @min(position, max_backward_limit);
            var dictionary_start = @min(position, max_backward_limit);
            var sr: dict.SearchResult = .{
                .len = 0,
                .distance = 0,
                .score = min_score,
                .len_code_delta = 0,
            };
            self.hasher.findLongestMatch(
                window,
                &self.dist_cache,
                position,
                max_length,
                max_distance,
                dictionary_start,
                max_dictionary_distance,
                &sr,
            );
            if (sr.score > min_score) {
                var delayed: usize = 0;
                max_length -= 1;
                while (true) : (max_length -= 1) {
                    const cost_diff_lazy = 175;
                    var sr2: dict.SearchResult = .{
                        .len = if (self.quality < 5) @min(sr.len - 1, max_length) else 0,
                        .distance = 0,
                        .score = min_score,
                        .len_code_delta = 0,
                    };
                    max_distance = @min(position + 1, max_backward_limit);
                    dictionary_start = @min(position + 1, max_backward_limit);
                    self.hasher.findLongestMatch(
                        window,
                        &self.dist_cache,
                        position + 1,
                        max_length,
                        max_distance,
                        dictionary_start,
                        max_dictionary_distance,
                        &sr2,
                    );
                    if (sr2.score >= sr.score + cost_diff_lazy) {
                        position += 1;
                        insert_length += 1;
                        sr = sr2;
                        delayed += 1;
                        if (delayed < 4 and
                            position + self.hasher.hashTypeLength() < pos_end) continue;
                    }
                    break;
                }
                apply_random_heuristics = position + 2 * sr.len + spree;
                dictionary_start = @min(position, max_backward_limit);
                const distance_code = computeDistanceCode(
                    sr.distance,
                    dictionary_start,
                    &self.dist_cache,
                );
                if (sr.distance <= dictionary_start and distance_code > 0) {
                    self.dist_cache[3] = self.dist_cache[2];
                    self.dist_cache[2] = self.dist_cache[1];
                    self.dist_cache[1] = self.dist_cache[0];
                    self.dist_cache[0] = @intCast(sr.distance);
                    self.hasher.prepareDistanceCache(&self.dist_cache);
                }
                assert(self.commands.len < self.commands.buffer.len);
                const dist = match.prefixEncodeCopyDistance(distance_code);
                const code_len: usize = @intCast(
                    @as(i64, @intCast(sr.len)) + sr.len_code_delta,
                );
                self.commands.buffer[self.commands.len] = .{
                    .cmd_prefix = match.lengthCode(
                        insert_length,
                        code_len,
                        (dist.code & 0x3FF) == 0,
                    ),
                    .dist_prefix = dist.code,
                    .insert_len = @intCast(insert_length),
                    .copy_len_code = @intCast(code_len),
                    .copy_len = @intCast(sr.len),
                    .dist_extra = dist.extra,
                };
                self.commands.len += 1;
                self.commands.literals += insert_length;
                insert_length = 0;
                var range_start = position + 2;
                const range_end = @min(position + sr.len, store_end);
                if (sr.distance < (sr.len >> 2)) {
                    range_start = @min(
                        range_end,
                        @max(range_start, position + sr.len - (sr.distance << 2)),
                    );
                }
                self.hasher.storeRange(window, range_start, range_end);
                position += sr.len;
            } else {
                insert_length += 1;
                position += 1;
                if (position > apply_random_heuristics) {
                    if (position > apply_random_heuristics + 4 * spree) {
                        const margin = @max(lookahead - 1, 4);
                        const pos_jump = @min(position + 16, pos_end - margin);
                        while (position < pos_jump) : (position += 4) {
                            self.hasher.store(window, position);
                            insert_length += 4;
                        }
                    } else {
                        const margin = @max(lookahead - 1, 2);
                        const pos_jump = @min(position + 8, pos_end - margin);
                        while (position < pos_jump) : (position += 2) {
                            self.hasher.store(window, position);
                            insert_length += 2;
                        }
                    }
                }
            }
        }
        insert_length += pos_end - position;
        self.commands.last_insert_len = insert_length;
    }

    /// The reference's `BrotliCreateZopfliBackwardReferences` (q10) and
    /// `BrotliCreateHqZopfliBackwardReferences` (q11): the optimal-parse
    /// pass over this input block, appending its commands.
    fn findOptimalReferences(
        self: *HighState,
        position: usize,
        num_bytes: usize,
    ) error{OutOfMemory}!void {
        const commands_remaining = self.commands.buffer[self.commands.len..];
        const count = if (self.quality == 10)
            try zopfli.createZopfliBackwardReferences(
                self.allocator,
                num_bytes,
                position,
                self.window,
                self.quality,
                self.lgwin,
                &self.dist_cache,
                &self.hasher,
                commands_remaining,
                &self.commands.last_insert_len,
                &self.commands.literals,
            )
        else
            try zopfli.createHqZopfliBackwardReferences(
                self.allocator,
                num_bytes,
                position,
                self.window,
                self.quality,
                self.lgwin,
                &self.dist_cache,
                &self.hasher,
                commands_remaining,
                &self.commands.last_insert_len,
                &self.commands.literals,
            );
        self.commands.len += count;
    }

    /// The reference's `ShouldCompress`.
    fn shouldCompress(self: *HighState, bytes: usize) bool {
        if (bytes <= 2) return false;
        if (self.commands.len < (bytes >> 8) + 2) {
            const literals: f64 = @floatFromInt(self.commands.literals);
            const byte_count: f64 = @floatFromInt(bytes);
            if (literals > 0.99 * byte_count) {
                var literal_histo: [256]u32 = @splat(0);
                const sample_rate = 13;
                const inv_sample_rate = 1.0 / 13.0;
                const min_entropy = 7.92;
                const bit_cost_threshold = byte_count * min_entropy * inv_sample_rate;
                const samples = (bytes + sample_rate - 1) / sample_rate;
                var pos = self.last_flush_pos;
                for (0..samples) |_| {
                    literal_histo[self.window.get(pos)] += 1;
                    pos += sample_rate;
                }
                if (math.bitsEntropy(&literal_histo) > bit_cost_threshold) return false;
            }
        }
        return true;
    }

    /// The reference's `WriteMetaBlockInternal` at q4-q9: the stored form
    /// when it does not pay, otherwise the greedy split, histogram
    /// optimization, and `BrotliStoreMetaBlock`, sized before it is written.
    fn writeMetaBlock(self: *HighState, bytes: usize, is_last: bool) HighError!void {
        if (bytes == 0) {
            try self.writer.writeBits(3, 2);
            try self.writer.byteAlign();
            return;
        }
        if (!self.shouldCompress(bytes)) {
            self.dist_cache[0..4].* = self.saved_dist_cache;
            try self.emitChecked(bytes, is_last, storeUncompressed);
            return;
        }
        if (self.quality >= 10) {
            try self.writeCompressedHq(bytes, is_last);
            return;
        }
        const decision = context.decideOverLiteralContextModeling(
            self.window,
            self.last_flush_pos,
            bytes,
            self.quality,
            self.size_hint,
        );
        var split = blocks.buildMetaBlockGreedy(
            self.window,
            self.last_flush_pos,
            self.prev_byte,
            self.prev_byte2,
            decision,
            self.commands.buffer[0..self.commands.len],
            &self.split_buffers,
        );
        blocks.optimizeHistograms(&split);
        const mark = self.writer.mark();
        const sink = self.writer.sink;
        self.writer.sink = .{ .count = {} };
        try self.storeCompressed(split, bytes, is_last);
        const compressed_bits = self.writer.bit_pos - mark.bit_pos;
        self.writer.restore(mark);
        self.writer.sink = sink;
        const compressed_bytes = (mark.bit_pos % 8 + compressed_bits) / 8;
        if (bytes + 4 < compressed_bytes) {
            self.dist_cache[0..4].* = self.saved_dist_cache;
            try self.emitChecked(bytes, is_last, storeUncompressed);
            return;
        }
        if (sink.room(mark.written)) |room| {
            if (compressed_bytes > room) return error.BufferTooSmall;
        }
        try self.storeCompressed(split, bytes, is_last);
    }

    /// The reference's q10/q11 `WriteMetaBlockInternal` compressed branch:
    /// build the HQ split/clusters, optimize the histograms, size the
    /// emission, and roll back to the uncompressed form when it does not pay.
    fn writeCompressedHq(self: *HighState, bytes: usize, is_last: bool) HighError!void {
        const allocator = self.allocator;
        const ctx_mode = context.chooseContextMode(
            self.quality,
            self.window,
            self.last_flush_pos,
            bytes,
        );
        var mb = try hq_blocks.buildMetaBlock(
            allocator,
            self.window,
            self.last_flush_pos,
            self.prev_byte,
            self.prev_byte2,
            self.commands.buffer[0..self.commands.len],
            ctx_mode,
            params.default_distance_params,
            self.quality,
        );
        defer mb.deinit(allocator);
        const mark = self.writer.mark();
        const sink = self.writer.sink;
        self.writer.sink = .{ .count = {} };
        try self.storeCompressedHq(mb, bytes, is_last);
        const compressed_bits = self.writer.bit_pos - mark.bit_pos;
        self.writer.restore(mark);
        self.writer.sink = sink;
        const compressed_bytes = (mark.bit_pos % 8 + compressed_bits) / 8;
        if (bytes + 4 < compressed_bytes) {
            self.dist_cache[0..4].* = self.saved_dist_cache;
            try self.emitChecked(bytes, is_last, storeUncompressed);
            return;
        }
        if (sink.room(mark.written)) |room| {
            if (compressed_bytes > room) return error.BufferTooSmall;
        }
        try self.storeCompressedHq(mb, bytes, is_last);
    }

    fn storeCompressedHq(
        self: *HighState,
        mb: hq_blocks.MetaBlockSplitHq,
        bytes: usize,
        is_last: bool,
    ) EmitError!void {
        try bitstream.storeMetaBlockHq(
            self.window,
            self.last_flush_pos,
            bytes,
            self.prev_byte,
            self.prev_byte2,
            is_last,
            mb.literal_context_mode,
            self.commands.buffer[0..self.commands.len],
            mb,
            &self.hq_scratch.?,
            &self.writer,
        );
    }

    /// Emit one form only when the target has room: count, then write.
    fn emitChecked(
        self: *HighState,
        bytes: usize,
        is_last: bool,
        comptime emit: fn (*HighState, usize, bool) EmitError!void,
    ) EmitError!void {
        const mark = self.writer.mark();
        const sink = self.writer.sink;
        self.writer.sink = .{ .count = {} };
        try emit(self, bytes, is_last);
        const bits = self.writer.bit_pos - mark.bit_pos;
        self.writer.restore(mark);
        self.writer.sink = sink;
        const emitted_bytes = (mark.bit_pos % 8 + bits) / 8;
        if (sink.room(mark.written)) |room| {
            if (emitted_bytes > room) return error.BufferTooSmall;
        }
        try emit(self, bytes, is_last);
    }

    fn emitEmpty(self: *HighState) EmitError!void {
        const mark = self.writer.mark();
        const sink = self.writer.sink;
        self.writer.sink = .{ .count = {} };
        try self.writer.writeBits(3, 2);
        try self.writer.byteAlign();
        const bits = self.writer.bit_pos - mark.bit_pos;
        self.writer.restore(mark);
        self.writer.sink = sink;
        const emitted_bytes = (mark.bit_pos % 8 + bits) / 8;
        if (sink.room(mark.written)) |room| {
            if (emitted_bytes > room) return error.BufferTooSmall;
        }
        try self.writer.writeBits(3, 2);
        try self.writer.byteAlign();
    }

    fn storeCompressed(
        self: *HighState,
        split: blocks.MetaBlockSplit,
        bytes: usize,
        is_last: bool,
    ) EmitError!void {
        try bitstream.storeMetaBlock(
            self.window,
            self.last_flush_pos,
            bytes,
            self.prev_byte,
            self.prev_byte2,
            is_last,
            2, // CONTEXT_UTF8
            self.commands.buffer[0..self.commands.len],
            split,
            &self.store_scratch,
            &self.writer,
        );
    }

    /// §9.2 — `BrotliStoreUncompressedMetaBlock`: the header, byte align,
    /// the bytes, and the empty last pair when final.
    fn storeUncompressed(self: *HighState, bytes: usize, is_last: bool) EmitError!void {
        const w = &self.writer;
        try w.writeBits(0, 1);
        const mlen = bits_mod.encodeMlen(bytes);
        try w.writeBits(mlen.nibbles, 2);
        try w.writeBits(mlen.bits, mlen.nbits);
        try w.writeBits(1, 1);
        try w.byteAlign();
        var pos = self.last_flush_pos;
        var remaining = bytes;
        while (remaining != 0) : (remaining -= 1) {
            try w.writeBits(self.window.get(pos), 8);
            pos += 1;
        }
        if (is_last) {
            try w.writeBits(3, 2);
            try w.byteAlign();
        }
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "the q4 state allocates and frees a flat run" {
    var target: [4096]u8 = @splat(0);
    var state = try HighState.init(
        testing.allocator,
        4,
        16,
        4,
        BitWriter.init(.{ .slice = &target }),
        .{ .flat = "abcabcabcabc" },
    );
    defer state.deinit();
    try bits_mod.storeWindowBits(&state.writer, 16);
    try state.run(12);
    try testing.expect(state.writer.bytePos() > 0);
}
