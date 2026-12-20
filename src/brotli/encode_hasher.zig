//! The q4-q9 match finders (RFC 7932 §4): the reference's hashers `H4`,
//! `H54`, `H5`, `H6`, `H40`, `H41`, `H42`, `H58`, and `H68`, the
//! `Window` accessor that gives C's ring-buffer semantics, the extended
//! distance cache, and the shared match-length loop.
//!
//! Ported from google/brotli v1.2.1 `c/enc/hash.h`,
//! `hash_longest_match_quickly_inc.h`, `hash_longest_match_inc.h`,
//! `hash_longest_match64_inc.h`, `hash_longest_match_simd_inc.h`,
//! `hash_longest_match64_simd_inc.h`, `hash_forgetful_chain_inc.h`,
//! `hash_base.h`, `matching_tag_mask.h`, and `find_match_length.h`
//! (`THIRD_PARTY.md`). The reference CLI on aarch64 uses the scalar
//! `GetMatchingTagMask` path and `BROTLI_MAX_SIMD_QUALITY` 6.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const fastmem = @import("fastmem");

const common = @import("common.zig");
const dict = @import("encode_dict.zig");
const dict_lut = @import("encode_dict_lut.zig");
const math = @import("encode_math.zig");
const params = @import("encode_params.zig");

/// The reference's `kHashMul32`.
pub const hash_mul32: u32 = 0x1E35A7BD;
/// The reference's `kHashMul64`.
pub const hash_mul64: u64 = 0x1FE35A7B_D3579BD3;

/// The input the matcher searches, addressed by absolute stream position.
///
/// `bytes` is the flat input (one-shot) or the ring (Writer) and `mask` maps
/// a position to its index. Reads at or past `block_end` return zero: the
/// reference's ring carries zeros in the seven bytes past the copied input
/// on its first lap, and the matcher's compare byte may land exactly on the
/// block end (the `E5` register). `block_end` is the absolute position one
/// past the last input byte the matcher may see.
pub const Window = struct {
    bytes: []const u8,
    mask: usize,
    block_end: usize,

    /// The byte at `position`, or zero past the block end.
    pub fn get(self: Window, position: usize) u8 {
        if (position >= self.block_end) return 0;
        return self.bytes[position & self.mask];
    }

    /// The byte at `position` with no block-end guard: all callers guarantee
    /// the position is inside the current block.
    fn raw(self: Window, position: usize) u8 {
        return self.bytes[position & self.mask];
    }

    /// A little-endian 64-bit load at `position`; the caller guarantees all
    /// eight bytes are inside the current block. Falls back to a masked
    /// byte assembly when the load crosses the ring's end.
    fn load64(self: Window, position: usize) u64 {
        const offset = position & self.mask;
        if (offset + 8 <= self.bytes.len) {
            return common.readInt(u64, self.bytes[offset..][0..8]);
        }
        var value: u64 = 0;
        for (0..8) |i| {
            value |= @as(u64, self.raw(position + i)) << @intCast(8 * i);
        }
        return value;
    }

    /// A little-endian 32-bit load at `position`; all four bytes are inside
    /// the current block.
    pub fn load32(self: Window, position: usize) u32 {
        const offset = position & self.mask;
        if (offset + 4 <= self.bytes.len) {
            return common.readInt(u32, self.bytes[offset..][0..4]);
        }
        var value: u32 = 0;
        for (0..4) |i| {
            value |= @as(u32, self.raw(position + i)) << @intCast(8 * i);
        }
        return value;
    }

    /// A little-endian 32-bit compare load, where the last byte may sit at
    /// the block end and must read as zero (C's ring slack).
    fn load32End(self: Window, position: usize) u32 {
        if (position + 4 <= self.block_end) return self.load32(position);
        var value: u32 = 0;
        for (0..4) |i| {
            value |= @as(u32, self.get(position + i)) << @intCast(8 * i);
        }
        return value;
    }
};

/// A `distance_cache` entry as the reference casts its `int` to `size_t`:
/// negative entries become huge values and fail the `prev < cur` checks.
fn cacheAsUsize(value: i32) usize {
    return @bitCast(@as(isize, value));
}

/// The reference's `FindMatchLengthWithLimit` over the window.
pub fn findMatchLength(window: Window, source: usize, target: usize, limit: usize) usize {
    var matched: usize = 0;
    while (matched + 8 <= limit) : (matched += 8) {
        const a = window.load64(source + matched);
        const b = window.load64(target + matched);
        if (a != b) return matched + (@ctz(a ^ b) >> 3);
    }
    while (matched < limit and window.raw(source + matched) == window.raw(target + matched)) {
        matched += 1;
    }
    return matched;
}

/// One candidate match of the optimal-parse hasher: the reference's
/// `BackwardMatch`. `length_and_code` packs the produced length in the high
/// 27 bits and the copy-code length's low 5 bits (zero when the length code
/// equals the produced length, as for window matches).
pub const BackwardMatch = struct {
    distance: u32,
    length_and_code: u32,

    pub fn length(self: BackwardMatch) usize {
        return self.length_and_code >> 5;
    }

    pub fn lengthCode(self: BackwardMatch) usize {
        const code = self.length_and_code & 31;
        return if (code != 0) code else self.length();
    }

    pub fn initWindow(distance: usize, len: usize) BackwardMatch {
        return .{
            .distance = @truncate(distance),
            .length_and_code = @truncate(len << 5),
        };
    }

    pub fn initDictionary(distance: usize, len: usize, len_code: usize) BackwardMatch {
        return .{
            .distance = @truncate(distance),
            .length_and_code = @truncate((len << 5) |
                (if (len == len_code) @as(usize, 0) else len_code)),
        };
    }
};

/// `GetMatchingTagMask` in its scalar little-endian 64-bit form (the
/// reference CLI on aarch64 has no SSE2): bit j is set when `tag_bucket[j]`
/// equals `tag`, rotated right by `head` within the block's width.
fn matchingTagMask(block_size: usize, tag: u8, tag_bucket: []const u8, head: usize) u64 {
    var matches: u64 = 0;
    var j: usize = 0;
    while (j < block_size) : (j += 1) {
        if (tag_bucket[j] == tag) matches |= @as(u64, 1) << @intCast(j);
    }
    const chunk_count = block_size / 16;
    if (chunk_count == 1) {
        const value: u16 = @truncate(matches);
        const count: u4 = @intCast(head & 0x0F);
        const back: u4 = @intCast((@as(u32, 0) -% @as(u32, count)) & 0x0F);
        return (value >> count) | (value << back);
    }
    if (chunk_count == 2) {
        const value: u32 = @truncate(matches);
        const count: u5 = @intCast(head & 0x1F);
        const back: u5 = @intCast((@as(u32, 0) -% @as(u32, count)) & 0x1F);
        return (value >> count) | (value << back);
    }
    const count: u6 = @intCast(head & 0x3F);
    const back: u6 = @intCast((@as(u32, 0) -% @as(u32, count)) & 0x3F);
    return (matches >> count) | (matches << back);
}

/// The reference's `HashLongestMatchQuickly::HashBytes` at `hash_len` bytes.
fn hashQuickly(window: Window, position: usize, hash_len: usize, bucket_bits: u6) usize {
    const word = window.load64(position);
    const left: u6 = @intCast(64 - 8 * hash_len);
    const right: u6 = @intCast(64 - @as(usize, bucket_bits));
    const h = (word << left) *% hash_mul64;
    return @intCast(h >> right);
}

fn hash4(window: Window, position: usize, shift: u5) u32 {
    const h = window.load32(position) *% hash_mul32;
    return h >> shift;
}

/// The forgetful chain's slot: a 16-bit backward delta and the next slot.
const Slot = struct {
    delta: u16,
    next: u16,
};

/// The hasher tables and the shared dictionary throttle counters.
// ast-grep-ignore: public-struct-field-default -- internal hasher: fields are the init state
pub const Hasher = struct {
    allocator: Allocator,
    spec: params.HasherSpec,
    /// Chain bucket tables (H5/H6/H58/H68): buckets indexed by
    /// `key * block_size + slot`.
    buckets: []u32 = &.{},
    /// Chain occupancy counters (H5/H6) or unwinding counts (H58/H68).
    num: []u16 = &.{},
    /// Tag ring for H58/H68.
    tags: []u8 = &.{},
    /// Forgetful chain (H40/H41/H42): bucket head address, head slot, tiny
    /// hash filter, bank slots, and per-bank free slot cursors.
    addr: []u32 = &.{},
    head: []u16 = &.{},
    tiny_hash: []u8 = &.{},
    banks: []Slot = &.{},
    free_slot_idx: []u16 = &.{},
    bank_bits: u6 = 0,
    max_hops: usize = 0,
    /// H10 binary-tree hasher: the window's `2^lgwin` forest over the same
    /// `buckets` table, keyed by `pos & window_mask`.
    forest: []u32 = &.{},
    window_mask: usize = 0,
    invalid_pos: u32 = 0,
    lgwin: u6 = 0,
    dict_counters: dict.Counters = .zero,

    /// Allocate the hasher's tables and prepare them for a fresh stream.
    /// The caller's allocator owns the memory until `deinit`. `one_shot_input`
    /// is the reference's `HasherSetup` `one_shot` input size: for H10 it
    /// shrinks the forest to `2 * min(1 << lgwin, input_size)` nodes; null
    /// allocates the full `2 * (1 << lgwin)` forest.
    pub fn init(
        allocator: Allocator,
        spec: params.HasherSpec,
        quality: u4,
        lgwin: u6,
        one_shot_input: ?usize,
    ) error{OutOfMemory}!Hasher {
        var self: Hasher = .{ .allocator = allocator, .spec = spec };
        errdefer self.deinit();
        switch (spec.kind) {
            .h4, .h54 => {
                const bucket_size: usize = @as(usize, 1) << @intCast(spec.bucket_bits);
                self.buckets = try allocator.alloc(u32, bucket_size);
                fastmem.set(u32, self.buckets, 0);
            },
            .h5, .h6, .h58, .h68 => {
                const bucket_size: usize = @as(usize, 1) << @intCast(spec.bucket_bits);
                const block_size: usize = @as(usize, 1) << @intCast(spec.block_bits);
                self.num = try allocator.alloc(u16, bucket_size);
                if (spec.kind == .h58 or spec.kind == .h68) {
                    fastmem.set(u8, std.mem.sliceAsBytes(self.num), 0xFF);
                    self.tags = try allocator.alloc(u8, bucket_size * block_size);
                    fastmem.set(u8, self.tags, 0);
                } else {
                    fastmem.set(u16, self.num, 0);
                }
                self.buckets = try allocator.alloc(u32, bucket_size * block_size);
                fastmem.set(u32, self.buckets, 0);
            },
            .h10 => {
                self.lgwin = lgwin;
                const bucket_size: usize = @as(usize, 1) << 17;
                self.window_mask = (@as(usize, 1) << @intCast(lgwin)) - 1;
                self.invalid_pos = @truncate(0 -% self.window_mask);
                self.buckets = try allocator.alloc(u32, bucket_size);
                fastmem.set(u32, self.buckets, self.invalid_pos);
                var num_nodes: usize = @as(usize, 1) << @intCast(lgwin);
                if (one_shot_input) |n| {
                    if (n < num_nodes) num_nodes = n;
                }
                if (num_nodes == 0) num_nodes = 1;
                self.forest = try allocator.alloc(u32, 2 * num_nodes);
            },
            .h40, .h41, .h42 => {
                const bucket_size: usize = 1 << 15;
                self.addr = try allocator.alloc(u32, bucket_size);
                fastmem.set(u8, std.mem.sliceAsBytes(self.addr), 0xCC);
                self.head = try allocator.alloc(u16, bucket_size);
                fastmem.set(u16, self.head, 0);
                self.tiny_hash = try allocator.alloc(u8, 1 << 16);
                fastmem.set(u8, self.tiny_hash, 0);
                self.bank_bits = if (spec.kind == .h42) 9 else 16;
                const num_banks: usize = if (spec.kind == .h42) 512 else 1;
                self.banks = try allocator.alloc(Slot, num_banks << @intCast(self.bank_bits));
                fastmem.set(u8, std.mem.sliceAsBytes(self.banks), 0);
                self.free_slot_idx = try allocator.alloc(u16, num_banks);
                fastmem.set(u16, self.free_slot_idx, 0);
                self.max_hops = @as(usize, if (quality > 6) 7 else 8) <<
                    @intCast(quality - 4);
            },
        }
        return self;
    }

    /// Release every table. Safe on a zeroed or already-freed hasher.
    pub fn deinit(self: *Hasher) void {
        const allocator = self.allocator;
        if (self.buckets.len != 0) allocator.free(self.buckets);
        if (self.num.len != 0) allocator.free(self.num);
        if (self.tags.len != 0) allocator.free(self.tags);
        if (self.addr.len != 0) allocator.free(self.addr);
        if (self.head.len != 0) allocator.free(self.head);
        if (self.tiny_hash.len != 0) allocator.free(self.tiny_hash);
        if (self.banks.len != 0) allocator.free(self.banks);
        if (self.free_slot_idx.len != 0) allocator.free(self.free_slot_idx);
        if (self.forest.len != 0) allocator.free(self.forest);
        self.buckets = &.{};
        self.num = &.{};
        self.tags = &.{};
        self.addr = &.{};
        self.head = &.{};
        self.tiny_hash = &.{};
        self.banks = &.{};
        self.free_slot_idx = &.{};
        self.forest = &.{};
        self.* = undefined;
    }

    /// The reference's `HashTypeLength`: the number of positions the hash
    /// depends on, and the loop condition's guard.
    pub fn hashTypeLength(self: *const Hasher) usize {
        return switch (self.spec.kind) {
            .h4, .h54 => 8,
            .h5, .h40, .h41, .h42, .h58, .h10 => 4,
            .h6, .h68 => 8,
        };
    }

    /// The reference's `StoreLookahead`: how many bytes a store reads.
    pub fn storeLookahead(self: *const Hasher) usize {
        return switch (self.spec.kind) {
            .h10 => 128,
            else => self.hashTypeLength(),
        };
    }

    /// The reference's `PrepareDistanceCache`: fill entries 4..16 with the
    /// ±1..3 neighbours of the two most recent distances.
    pub fn prepareDistanceCache(self: *const Hasher, cache: *[16]i32) void {
        const count: usize = self.spec.num_last_distances;
        if (count <= 4) return;
        const last = cache[0];
        cache[4] = last - 1;
        cache[5] = last + 1;
        cache[6] = last - 2;
        cache[7] = last + 2;
        cache[8] = last - 3;
        cache[9] = last + 3;
        if (count > 10) {
            const next = cache[1];
            cache[10] = next - 1;
            cache[11] = next + 1;
            cache[12] = next - 2;
            cache[13] = next + 2;
            cache[14] = next - 3;
            cache[15] = next + 3;
        }
    }

    /// The reference's `StitchToPreviousBlock`: the bytes before the new
    /// block can only be hashed now that their lookahead exists (three at
    /// q4-q9, 127 at H10).
    pub fn stitch(self: *Hasher, window: Window, position: usize, num_bytes: usize) void {
        if (self.spec.kind == .h10) {
            self.stitchH10(window, position, num_bytes);
            return;
        }
        if (num_bytes >= self.hashTypeLength() - 1 and position >= 3) {
            self.store(window, position - 3);
            self.store(window, position - 2);
            self.store(window, position - 1);
        }
    }

    fn stitchH10(self: *Hasher, window: Window, position: usize, num_bytes: usize) void {
        if (num_bytes >= 3 and position >= 128) {
            // Store the last 127 positions, which need both blocks' bytes.
            const i_start = position - 127;
            const i_end = @min(position, i_start + num_bytes);
            var i = i_start;
            while (i < i_end) : (i += 1) {
                const max_backward = self.window_mask - @max(15, position - i);
                _ = self.storeAndFindMatches(window, i, 128, max_backward, null, null);
            }
        }
    }

    /// The reference's `StoreRange`.
    pub fn storeRange(self: *Hasher, window: Window, start: usize, end: usize) void {
        if (self.spec.kind == .h10) {
            self.storeRangeH10(window, start, end);
            return;
        }
        var i = start;
        while (i < end) : (i += 1) self.store(window, i);
    }

    /// H10's `StoreRange`: full stores for the last 63 positions, and every
    /// eighth position before that once the range reaches 512.
    fn storeRangeH10(self: *Hasher, window: Window, ix_start: usize, ix_end: usize) void {
        var i = ix_start;
        var j = ix_start;
        if (ix_start + 63 <= ix_end) i = ix_end - 63;
        if (ix_start + 512 <= i) {
            while (j < i) : (j += 8) self.store(window, j);
        }
        while (i < ix_end) : (i += 1) self.store(window, i);
    }

    /// The reference's `Store` for the resolved hasher.
    pub fn store(self: *Hasher, window: Window, position: usize) void {
        switch (self.spec.kind) {
            .h4, .h54 => {
                const hash_len: usize = if (self.spec.kind == .h4) 5 else 7;
                const key = hashQuickly(window, position, hash_len, self.spec.bucket_bits);
                const off = position & 24;
                const mask = (@as(usize, 1) << @intCast(self.spec.bucket_bits)) - 1;
                self.buckets[(key + off) & mask] = @truncate(position);
            },
            .h5 => {
                const shift: u5 = @intCast(32 - @as(usize, self.spec.bucket_bits));
                const key: usize = hash4(window, position, shift);
                const block_size: usize = @as(usize, 1) << @intCast(self.spec.block_bits);
                const minor = @as(usize, self.num[key]) & (block_size - 1);
                const offset = minor + (key << @intCast(self.spec.block_bits));
                self.num[key] +%= 1;
                self.buckets[offset] = @truncate(position);
            },
            .h6 => {
                const hash_mul = hash_mul64 << (64 - 40);
                const h = window.load64(position) *% hash_mul;
                const key: usize = @intCast(h >> @intCast(64 - 15));
                const block_size: usize = @as(usize, 1) << @intCast(self.spec.block_bits);
                const minor = @as(usize, self.num[key]) & (block_size - 1);
                const offset = minor + (key << @intCast(self.spec.block_bits));
                self.num[key] +%= 1;
                self.buckets[offset] = @truncate(position);
            },
            .h58 => {
                const shift: u5 = @intCast(32 - @as(usize, self.spec.bucket_bits) - 8);
                const hash = hash4(window, position, shift);
                const key: usize = hash >> 8;
                const tag: u8 = @truncate(hash);
                self.storeTagged(key, tag, position);
            },
            .h68 => {
                const hash_mul = hash_mul64 << (64 - 40);
                const h = window.load64(position) *% hash_mul;
                const hash = h >> @intCast(64 - 15 - 8);
                const key: usize = @intCast(hash >> 8);
                const tag: u8 = @truncate(hash);
                self.storeTagged(key, tag, position);
            },
            .h40, .h41, .h42 => self.storeForgetful(window, position),
            .h10 => {
                _ = self.storeAndFindMatches(
                    window,
                    position,
                    128,
                    self.window_mask - 15,
                    null,
                    null,
                );
            },
        }
    }

    fn storeTagged(self: *Hasher, key: usize, tag: u8, position: usize) void {
        const block_size: usize = @as(usize, 1) << @intCast(self.spec.block_bits);
        const minor = @as(usize, self.num[key]) & (block_size - 1);
        const offset = minor + (key << @intCast(self.spec.block_bits));
        self.num[key] -%= 1;
        self.buckets[offset] = @truncate(position);
        self.tags[offset] = tag;
    }

    fn storeForgetful(self: *Hasher, window: Window, position: usize) void {
        const key: usize = hash4(window, position, 32 - 15);
        const bank_bits = self.bank_bits;
        const bank_size: usize = @as(usize, 1) << @intCast(bank_bits);
        const num_banks: usize = if (self.spec.kind == .h42) 512 else 1;
        const bank = key & (num_banks - 1);
        const slot_index = @as(usize, self.free_slot_idx[bank]) & (bank_size - 1);
        self.free_slot_idx[bank] +%= 1;
        var delta = position -% @as(usize, self.addr[key]);
        if (delta > 0xFFFF) delta = 0xFFFF;
        self.tiny_hash[@as(u16, @truncate(position))] = @truncate(key);
        const slot = &self.banks[bank * bank_size + slot_index];
        slot.delta = @truncate(delta);
        slot.next = self.head[key];
        self.addr[key] = @truncate(position);
        self.head[key] = @truncate(slot_index);
    }

    /// The reference's H10 `StoreAndFindMatches`: hash four bytes, walk the
    /// bucket's binary tree (at most 64 nodes), record strictly increasing
    /// match lengths, and re-root the tree at `cur_ix` when a full 128-byte
    /// sequence is available. Returns the number of matches written into
    /// `matches` (which starts at the first free slot).
    fn storeAndFindMatches(
        self: *Hasher,
        window: Window,
        cur_ix: usize,
        max_length: usize,
        max_backward: usize,
        best_len: ?*usize,
        matches: ?[]BackwardMatch,
    ) usize {
        assert(self.spec.kind == .h10);
        const forest = self.forest;
        const window_mask = self.window_mask;
        const invalid = self.invalid_pos;
        const max_comp_len = @min(max_length, 128);
        const should_reroot_tree = max_length >= 128;
        const hash = window.load32(cur_ix) *% hash_mul32;
        const key: usize = hash >> (32 - 17);
        var prev_ix: usize = self.buckets[key];
        var node_left: usize = 2 * (cur_ix & window_mask);
        var node_right: usize = 2 * (cur_ix & window_mask) + 1;
        var best_len_left: usize = 0;
        var best_len_right: usize = 0;
        var depth_remaining: usize = 64;
        var count: usize = 0;
        if (should_reroot_tree) self.buckets[key] = @truncate(cur_ix);
        while (true) {
            const backward = cur_ix -% prev_ix;
            if (backward == 0 or backward > max_backward or depth_remaining == 0) {
                if (should_reroot_tree) {
                    forest[node_left] = invalid;
                    forest[node_right] = invalid;
                }
                break;
            }
            const cur_len = @min(best_len_left, best_len_right);
            const extension = findMatchLength(
                window,
                prev_ix + cur_len,
                cur_ix + cur_len,
                max_length - cur_len,
            );
            const len = cur_len + extension;
            if (matches) |m| {
                if (len > best_len.?.*) {
                    best_len.?.* = len;
                    m[count] = BackwardMatch.initWindow(backward, len);
                    count += 1;
                }
            }
            if (len >= max_comp_len) {
                if (should_reroot_tree) {
                    forest[node_left] = forest[2 * (prev_ix & window_mask)];
                    forest[node_right] = forest[2 * (prev_ix & window_mask) + 1];
                }
                break;
            }
            if (window.get(cur_ix + len) > window.get(prev_ix + len)) {
                best_len_left = len;
                if (should_reroot_tree) forest[node_left] = @truncate(prev_ix);
                node_left = 2 * (prev_ix & window_mask) + 1;
                prev_ix = forest[node_left];
            } else {
                best_len_right = len;
                if (should_reroot_tree) forest[node_right] = @truncate(prev_ix);
                node_right = 2 * (prev_ix & window_mask);
                prev_ix = forest[node_right];
            }
            depth_remaining -= 1;
        }
        return count;
    }

    /// The reference's H10 `FindAllMatches`: the short two-byte scan, the
    /// binary-tree walk, then the full static-dictionary LUT. Returns the
    /// number of matches written into `matches` (sorted by strictly
    /// increasing length and non-strictly increasing distance).
    pub fn findAllMatches(
        self: *Hasher,
        window: Window,
        cur_ix: usize,
        max_length: usize,
        max_backward: usize,
        dictionary_distance: usize,
        max_distance: usize,
        quality: u4,
        matches: []BackwardMatch,
    ) usize {
        assert(matches.len >= 128);
        const short_match_max_backward: usize = if (quality != 11) 16 else 64;
        var best_len: usize = 1;
        const stop: usize = if (cur_ix < short_match_max_backward)
            0
        else
            cur_ix - short_match_max_backward;
        var n: usize = 0;
        if (cur_ix != 0) {
            var i = cur_ix - 1;
            while (i > stop and best_len <= 2) : (i -= 1) {
                const backward = cur_ix - i;
                if (backward > max_backward) break;
                if (window.get(cur_ix) != window.get(i) or
                    window.get(cur_ix + 1) != window.get(i + 1)) continue;
                const len = findMatchLength(window, i, cur_ix, max_length);
                if (len > best_len) {
                    best_len = len;
                    matches[n] = BackwardMatch.initWindow(backward, len);
                    n += 1;
                }
            }
        }
        if (best_len < max_length) {
            n += self.storeAndFindMatches(
                window,
                cur_ix,
                max_length,
                max_backward,
                &best_len,
                matches[n..],
            );
        }
        var dict_matches: [dict_lut.max_match_len + 1]u32 = @splat(dict_lut.invalid_match);
        const minlen = @max(4, best_len + 1);
        if (dict_lut.findAllStaticDictionaryMatches(
            window,
            cur_ix,
            minlen,
            max_length,
            &dict_matches,
        )) {
            const maxlen = @min(dict_lut.max_match_len, max_length);
            var l = minlen;
            while (l <= maxlen) : (l += 1) {
                const dict_id = dict_matches[l];
                if (dict_id < dict_lut.invalid_match) {
                    const distance = dictionary_distance + (dict_id >> 5) + 1;
                    if (distance <= max_distance) {
                        matches[n] = BackwardMatch.initDictionary(
                            distance,
                            l,
                            dict_id & 31,
                        );
                        n += 1;
                    }
                }
            }
        }
        return n;
    }

    /// The reference's `FindLongestMatch` for the resolved hasher. Updates
    /// `out` only when a better candidate is found.
    pub fn findLongestMatch(
        self: *Hasher,
        window: Window,
        dist_cache: *const [16]i32,
        cur_ix: usize,
        max_length: usize,
        max_backward: usize,
        dictionary_distance: usize,
        max_distance: usize,
        out: *dict.SearchResult,
    ) void {
        switch (self.spec.kind) {
            .h4 => self.findQuickly(
                window,
                dist_cache,
                cur_ix,
                max_length,
                max_backward,
                dictionary_distance,
                max_distance,
                out,
                5,
                true,
            ),
            .h54 => self.findQuickly(
                window,
                dist_cache,
                cur_ix,
                max_length,
                max_backward,
                dictionary_distance,
                max_distance,
                out,
                7,
                false,
            ),
            .h5 => self.findChain(
                window,
                dist_cache,
                cur_ix,
                max_length,
                max_backward,
                dictionary_distance,
                max_distance,
                out,
                false,
                false,
            ),
            .h6 => self.findChain(
                window,
                dist_cache,
                cur_ix,
                max_length,
                max_backward,
                dictionary_distance,
                max_distance,
                out,
                false,
                true,
            ),
            .h58 => self.findChain(
                window,
                dist_cache,
                cur_ix,
                max_length,
                max_backward,
                dictionary_distance,
                max_distance,
                out,
                true,
                false,
            ),
            .h68 => self.findChain(
                window,
                dist_cache,
                cur_ix,
                max_length,
                max_backward,
                dictionary_distance,
                max_distance,
                out,
                true,
                true,
            ),
            .h40, .h41, .h42 => self.findForgetful(
                window,
                dist_cache,
                cur_ix,
                max_length,
                max_backward,
                dictionary_distance,
                max_distance,
                out,
            ),
            .h10 => unreachable,
        }
    }

    /// `H4`/`H54`: the quickly hasher with a four-slot sweep.
    fn findQuickly(
        self: *Hasher,
        window: Window,
        dist_cache: *const [16]i32,
        cur_ix: usize,
        max_length: usize,
        max_backward: usize,
        dictionary_distance: usize,
        max_distance: usize,
        out: *dict.SearchResult,
        comptime hash_len: usize,
        comptime use_dictionary: bool,
    ) void {
        const buckets = self.buckets;
        const bucket_mask = (@as(usize, 1) << @intCast(self.spec.bucket_bits)) - 1;
        const mask = window.mask;
        const best_len_in = out.len;
        var compare_char = window.get(cur_ix + best_len_in);
        const key = hashQuickly(window, cur_ix, hash_len, self.spec.bucket_bits);
        const min_score = out.score;
        var best_score = out.score;
        var best_len = best_len_in;
        const cached_backward = cacheAsUsize(dist_cache[0]);
        const prev_ix = cur_ix -% cached_backward;
        out.len_code_delta = 0;
        if (prev_ix < cur_ix) {
            if (compare_char == window.get(prev_ix + best_len)) {
                const len = findMatchLength(window, prev_ix, cur_ix, max_length);
                if (len >= 4) {
                    const score = math.backwardReferenceScoreUsingLastDistance(len);
                    if (best_score < score) {
                        out.len = len;
                        out.distance = cached_backward;
                        out.score = score;
                        best_len = len;
                        best_score = score;
                        compare_char = window.get(cur_ix + len);
                    }
                }
            }
        }
        var keys: [4]usize = undefined;
        for (0..4) |i| keys[i] = (key + (i << 3)) & bucket_mask;
        const key_out = keys[(cur_ix & 24) >> 3];
        for (keys) |bucket_key| {
            const stored: usize = buckets[bucket_key];
            const backward = cur_ix -% stored;
            if (compare_char != window.get(stored + best_len)) continue;
            if (backward == 0 or backward > max_backward) continue;
            const len = findMatchLength(window, stored, cur_ix, max_length);
            if (len >= 4) {
                const score = math.backwardReferenceScore(len, backward);
                if (best_score < score) {
                    best_len = len;
                    out.len = len;
                    compare_char = window.get(cur_ix + len);
                    best_score = score;
                    out.score = score;
                    out.distance = backward;
                }
            }
        }
        if (use_dictionary and min_score == out.score) {
            dict.search(
                true,
                window.bytes,
                mask,
                cur_ix,
                max_length,
                dictionary_distance,
                max_distance,
                &self.dict_counters,
                out,
            );
        }
        // The sweep has four slots, so `key_out` is always written.
        buckets[key_out] = @truncate(cur_ix);
    }

    /// `H5`/`H6`/`H58`/`H68`: the ring-bucket chain hasher, with `tagged`
    /// selecting H58/H68's tag-filtered bucket walk and `hash8` H6/H68's
    /// eight-byte hash.
    fn findChain(
        self: *Hasher,
        window: Window,
        dist_cache: *const [16]i32,
        cur_ix: usize,
        max_length: usize,
        max_backward: usize,
        dictionary_distance: usize,
        max_distance: usize,
        out: *dict.SearchResult,
        comptime tagged: bool,
        comptime hash8: bool,
    ) void {
        const mask = window.mask;
        const cur_masked = cur_ix & mask;
        const min_score = out.score;
        var best_score = out.score;
        var best_len = out.len;
        out.len = 0;
        out.len_code_delta = 0;
        const num_last: usize = self.spec.num_last_distances;
        for (0..num_last) |i| {
            const backward = cacheAsUsize(dist_cache[i]);
            const prev_ix = cur_ix -% backward;
            if (prev_ix >= cur_ix) continue;
            if (backward > max_backward) continue;
            if (cur_masked + best_len > mask) break;
            if ((prev_ix & mask) + best_len > mask or
                window.get(cur_ix + best_len) != window.get(prev_ix + best_len)) continue;
            const len = findMatchLength(window, prev_ix, cur_ix, max_length);
            if (len >= 3 or (len == 2 and i < 2)) {
                var score = math.backwardReferenceScoreUsingLastDistance(len);
                if (best_score < score) {
                    if (i != 0) score -= math.backwardReferencePenaltyUsingLastDistance(i);
                    if (best_score < score) {
                        best_score = score;
                        best_len = len;
                        out.len = best_len;
                        out.distance = backward;
                        out.score = best_score;
                    }
                }
            }
        }
        if (best_len < 3) best_len = 3;
        const block_size: usize = @as(usize, 1) << @intCast(self.spec.block_bits);
        const block_mask = block_size - 1;
        if (!tagged) {
            const key: usize = if (hash8) blk: {
                const hash_mul = hash_mul64 << (64 - 40);
                const h = window.load64(cur_ix) *% hash_mul;
                break :blk @intCast(h >> @intCast(64 - 15));
            } else hash4(window, cur_ix, @intCast(32 - self.spec.bucket_bits));
            const base = key << @intCast(self.spec.block_bits);
            const num = self.num[key];
            const down: usize = if (num > block_size) @as(usize, num) - block_size else 0;
            var i: usize = num;
            while (i > down) {
                i -= 1;
                const prev_ix: usize = self.buckets[base + (i & block_mask)];
                const backward = cur_ix -% prev_ix;
                if (backward > max_backward) break;
                const prev_masked = prev_ix & mask;
                if (cur_masked + best_len > mask) break;
                if (prev_masked + best_len > mask) continue;
                if (window.load32End(cur_ix + best_len - 3) !=
                    window.load32End(prev_ix + best_len - 3)) continue;
                if (hash8) {
                    const first4 = window.load32(cur_ix);
                    const current4 = window.load32(prev_ix);
                    if (first4 != current4) continue;
                    const len = findMatchLength(
                        window,
                        prev_ix + 4,
                        cur_ix + 4,
                        max_length - 4,
                    ) + 4;
                    const score = math.backwardReferenceScore(len, backward);
                    if (best_score < score) {
                        best_score = score;
                        best_len = len;
                        out.len = best_len;
                        out.distance = backward;
                        out.score = best_score;
                    }
                } else {
                    const len = findMatchLength(window, prev_ix, cur_ix, max_length);
                    if (len >= 4) {
                        const score = math.backwardReferenceScore(len, backward);
                        if (best_score < score) {
                            best_score = score;
                            best_len = len;
                            out.len = best_len;
                            out.distance = backward;
                            out.score = best_score;
                        }
                    }
                }
            }
            self.buckets[base + (@as(usize, self.num[key]) & block_mask)] = @truncate(cur_ix);
            self.num[key] +%= 1;
        } else {
            const hash: u64 = if (hash8) blk: {
                const hash_mul = hash_mul64 << (64 - 40);
                break :blk window.load64(cur_ix) *% hash_mul;
            } else blk: {
                const shift: u5 = @intCast(32 - @as(usize, self.spec.bucket_bits) - 8);
                break :blk hash4(window, cur_ix, shift);
            };
            const shift_bits: u6 = if (hash8)
                64 - 15 - 8
            else
                @intCast(32 - @as(usize, self.spec.bucket_bits) - 8);
            const hash_bits: u64 = if (hash8) hash >> shift_bits else hash;
            const key: usize = @intCast(hash_bits >> 8);
            const tag: u8 = @truncate(hash_bits);
            const base = key << @intCast(self.spec.block_bits);
            const head = (@as(usize, self.num[key]) + 1) & block_mask;
            const tag_bucket = self.tags[base .. base + block_size];
            var matches = matchingTagMask(block_size, tag, tag_bucket, head);
            const n: u16 = 65535 -% self.num[key];
            const unused: u64 = @intFromBool(block_size > n);
            const unused_mask = (unused << @intCast(@as(u64, n) & 63)) -% 1;
            matches &= unused_mask;
            while (matches != 0) : (matches &= matches - 1) {
                const bit: usize = @ctz(matches);
                const rb_index = (head + bit) & block_mask;
                const prev_ix: usize = self.buckets[base + rb_index];
                const backward = cur_ix -% prev_ix;
                if (backward > max_backward) break;
                if (cur_masked + best_len > mask) break;
                if ((prev_ix & mask) + best_len > mask) continue;
                if (window.load32End(cur_ix + best_len - 3) !=
                    window.load32End(prev_ix + best_len - 3)) continue;
                if (hash8) {
                    const first4 = window.load32(cur_ix);
                    const current4 = window.load32(prev_ix);
                    if (first4 != current4) continue;
                    const len = findMatchLength(
                        window,
                        prev_ix + 4,
                        cur_ix + 4,
                        max_length - 4,
                    ) + 4;
                    const score = math.backwardReferenceScore(len, backward);
                    if (best_score < score) {
                        best_score = score;
                        best_len = len;
                        out.len = best_len;
                        out.distance = backward;
                        out.score = best_score;
                    }
                } else {
                    const len = findMatchLength(window, prev_ix, cur_ix, max_length);
                    if (len >= 4) {
                        const score = math.backwardReferenceScore(len, backward);
                        if (best_score < score) {
                            best_score = score;
                            best_len = len;
                            out.len = best_len;
                            out.distance = backward;
                            out.score = best_score;
                        }
                    }
                }
            }
            const slot = @as(usize, self.num[key]) & block_mask;
            self.buckets[base + slot] = @truncate(cur_ix);
            self.tags[base + slot] = tag;
            self.num[key] -%= 1;
        }
        if (min_score == out.score) {
            dict.search(
                false,
                window.bytes,
                mask,
                cur_ix,
                max_length,
                dictionary_distance,
                max_distance,
                &self.dict_counters,
                out,
            );
        }
    }

    /// `H40`/`H41`/`H42`: the forgetful bank chain.
    fn findForgetful(
        self: *Hasher,
        window: Window,
        dist_cache: *const [16]i32,
        cur_ix: usize,
        max_length: usize,
        max_backward: usize,
        dictionary_distance: usize,
        max_distance: usize,
        out: *dict.SearchResult,
    ) void {
        const mask = window.mask;
        const cur_masked = cur_ix & mask;
        const min_score = out.score;
        var best_score = out.score;
        var best_len = out.len;
        out.len = 0;
        out.len_code_delta = 0;
        const key: usize = hash4(window, cur_ix, 32 - 15);
        const tiny_hash: u8 = @truncate(key);
        const num_last: usize = self.spec.num_last_distances;
        for (0..num_last) |i| {
            const backward = cacheAsUsize(dist_cache[i]);
            const prev_ix = cur_ix -% backward;
            if (i > 0 and self.tiny_hash[@as(u16, @truncate(prev_ix))] != tiny_hash) continue;
            if (prev_ix >= cur_ix or backward > max_backward) continue;
            const len = findMatchLength(window, prev_ix, cur_ix, max_length);
            if (len >= 2) {
                var score = math.backwardReferenceScoreUsingLastDistance(len);
                if (best_score < score) {
                    if (i != 0) score -= math.backwardReferencePenaltyUsingLastDistance(i);
                    if (best_score < score) {
                        best_score = score;
                        best_len = len;
                        out.len = best_len;
                        out.distance = backward;
                        out.score = best_score;
                    }
                }
            }
        }
        if (best_len < 3) best_len = 3;
        const num_banks: usize = if (self.spec.kind == .h42) 512 else 1;
        const bank_size: usize = @as(usize, 1) << @intCast(self.bank_bits);
        const bank = key & (num_banks - 1);
        var backward: usize = 0;
        var hops = self.max_hops;
        var delta = cur_ix -% @as(usize, self.addr[key]);
        var slot: usize = self.head[key];
        while (hops != 0) : (hops -= 1) {
            const last = slot;
            backward +%= delta;
            if (backward > max_backward) break;
            const prev_abs = cur_ix -% backward;
            const prev_masked = prev_abs & mask;
            const bank_slot = self.banks[bank * bank_size + last];
            slot = bank_slot.next;
            delta = bank_slot.delta;
            if (cur_masked + best_len > mask) continue;
            if (prev_masked + best_len > mask) continue;
            if (window.load32End(cur_ix + best_len - 3) !=
                window.load32End(prev_abs + best_len - 3)) continue;
            const len = findMatchLength(window, prev_abs, cur_ix, max_length);
            if (len >= 4) {
                const score = math.backwardReferenceScore(len, backward);
                if (best_score < score) {
                    best_score = score;
                    best_len = len;
                    out.len = best_len;
                    out.distance = backward;
                    out.score = best_score;
                }
            }
        }
        self.store(window, cur_ix);
        if (out.score == min_score) {
            dict.search(
                false,
                window.bytes,
                mask,
                cur_ix,
                max_length,
                dictionary_distance,
                max_distance,
                &self.dict_counters,
                out,
            );
        }
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "the q4 hasher finds a copy and leaves the distance at the match" {
    const text = "abcabcabcabc";
    var hasher: Hasher = try .init(testing.allocator, .{
        .kind = .h4,
        .bucket_bits = 17,
        .block_bits = 0,
        .num_last_distances = 0,
    }, 4, 16, null);
    defer hasher.deinit();
    const window: Window = .{
        .bytes = text,
        .mask = std.math.maxInt(usize),
        .block_end = text.len,
    };
    var cache: [16]i32 = @splat(0);
    cache[0] = 4;
    var sr: dict.SearchResult = .{ .len = 0, .distance = 0, .score = 0, .len_code_delta = 0 };
    hasher.findLongestMatch(window, &cache, 3, 9, 3, 3, 0x3FFFFFC, &sr);
    try testing.expectEqual(@as(usize, 9), sr.len);
    try testing.expectEqual(@as(usize, 3), sr.distance);
}
