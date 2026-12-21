//! The LZMA range encoder: the inverse of `range.zig` for the symbols the
//! LZMA1 core emits (`docs/specs/lzma-specification.txt`, "Range Decoder"
//! and "The Bit Decoding with Probability Model").
//!
//! The state machine is the standard LZMA range coder (`low`, `range`,
//! `cache`, `cache_size`): `encodeBit` mirrors `range.Decoder.decodeBit`'s
//! bound and probability update, `shiftLow` carries pending bytes out, and
//! `finish` flushes the five terminating bytes (the first is always
//! `0x00`, satisfying the decoder's first-byte check). `encodeDirectBits`
//! mirrors `decodeDirectBits`.
//!
//! The output is a caller slice. Once a byte does not fit, `emit` drops it
//! and sets `overflow`; the LZMA2 chunk layer uses that as its abort signal
//! to fall back to an uncompressed chunk (the partial range stream is
//! discarded and the next LZMA chunk resets the model state).

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const range = @import("range.zig");

/// `kTopValue`: the normalization threshold, shared with the decoder.
pub const top_value: u32 = range.top_value;

pub const Encoder = struct {
    /// The 64-bit low accumulator (`Low`).
    low: u64,
    /// The range width; starts at 0xFFFFFFFF.
    range: u32,
    /// How many delayed bytes (the cache and any 0xFF run) are pending.
    cache_size: u64,
    /// The delayed byte before the 0xFF run.
    cache: u8,
    /// The caller's output slice.
    out: []u8,
    /// How many bytes of `out` were written.
    pos: usize,
    /// Set when `emit` was called with no room; the output is incomplete.
    overflow: bool,

    pub fn init(out: []u8) Encoder {
        return .{
            .low = 0,
            .range = 0xffff_ffff,
            .cache_size = 1,
            .cache = 0,
            .out = out,
            .pos = 0,
            .overflow = false,
        };
    }

    /// Whether no more output can be written to `out`: the slice is full or
    /// a previous write already overflowed. The chunk layer checks this
    /// after each symbol to abort early.
    pub fn full(self: *const Encoder) bool {
        return self.overflow or self.pos >= self.out.len;
    }

    fn emit(self: *Encoder, byte: u8) void {
        if (self.pos < self.out.len) {
            self.out[self.pos] = byte;
            self.pos += 1;
        } else {
            self.overflow = true;
        }
    }

    /// `RangeEncoder::ShiftLow`: flush the delayed cache (and any carry) once
    /// `low`'s top byte can no longer be confused with the carry, then shift
    /// the low accumulator left eight bits.
    fn shiftLow(self: *Encoder) void {
        const low32: u32 = @truncate(self.low);
        const carry: u8 = @truncate(self.low >> 32);
        if (low32 < 0xff00_0000 or carry != 0) {
            var temp: u8 = self.cache;
            while (true) {
                self.emit(temp +% carry);
                temp = 0xff;
                self.cache_size -= 1;
                if (self.cache_size == 0) break;
            }
            self.cache = @truncate(low32 >> 24);
        }
        self.cache_size += 1;
        // `(uint32)Low << 8` in the reference: the low 24 bits move up.
        self.low = @as(u64, (low32 & 0x00ff_ffff) << 8);
    }

    /// Encode one bit with the 11-bit probability counter at `prob`,
    /// updating it with shift 5 exactly as the decoder's `decodeBit` does.
    pub fn encodeBit(self: *Encoder, prob: *u16, bit: u32) void {
        assert(bit <= 1);
        const v: u32 = prob.*;
        const bound: u32 = (self.range >> 11) * v;
        if (bit == 0) {
            self.range = bound;
            prob.* = @intCast(v + ((2048 - v) >> 5));
        } else {
            self.low += bound;
            self.range -= bound;
            prob.* = @intCast(v - (v >> 5));
        }
        if (self.range < top_value) {
            self.range <<= 8;
            self.shiftLow();
        }
    }

    /// A normal bit tree, MSB first: the inverse of `decodeBitTree`. `probs`
    /// has `1 << bits` counters (index 0 unused).
    pub fn encodeBitTree(self: *Encoder, probs: []u16, bits: u32, symbol: u32) void {
        assert(bits <= 16);
        assert(symbol < (@as(u32, 1) << @intCast(bits)));
        assert(probs.len >= @as(usize, 1) << @intCast(bits));
        var m: u32 = 1;
        var i = bits;
        while (i > 0) {
            i -= 1;
            const bit: u32 = (symbol >> @intCast(i)) & 1;
            self.encodeBit(&probs[m], bit);
            m = (m << 1) | bit;
        }
    }

    /// A reverse bit tree, LSB first: the inverse of `decodeBitTreeReverse`.
    pub fn encodeBitTreeReverse(self: *Encoder, probs: []u16, bits: u32, symbol: u32) void {
        assert(bits <= 16);
        assert(symbol < (@as(u32, 1) << @intCast(bits)));
        assert(probs.len >= @as(usize, 1) << @intCast(bits));
        var m: u32 = 1;
        var i: u32 = 0;
        while (i < bits) : (i += 1) {
            const bit: u32 = (symbol >> @intCast(i)) & 1;
            self.encodeBit(&probs[m], bit);
            m = (m << 1) | bit;
        }
    }

    /// Fixed 0.5-probability bits, most significant first: the inverse of
    /// `decodeDirectBits`.
    pub fn encodeDirectBits(self: *Encoder, value: u32, num_bits: u32) void {
        assert(num_bits >= 1);
        assert(num_bits <= 32);
        var left = num_bits;
        while (left > 0) {
            left -= 1;
            self.range >>= 1;
            if (((value >> @intCast(left)) & 1) != 0) self.low += self.range;
            if (self.range < top_value) {
                self.range <<= 8;
                self.shiftLow();
            }
        }
    }

    /// Flush the five terminating bytes (`RangeEncoder::Flush`). The first
    /// byte is `0x00`, the decoder's required initialization byte.
    pub fn finish(self: *Encoder) void {
        var i: usize = 0;
        while (i < 5) : (i += 1) self.shiftLow();
    }
};

// ---------------------------------------------------------------------------
// Tests. Spec: docs/specs/lzma-specification.txt, "Range Decoder" and "The
// Bit Decoding with Probability Model". Each encoding is decoded back
// through `range.Decoder`, the decoder half of the same contract.
// ---------------------------------------------------------------------------

test "range_encode: a zero stream initializes with a leading 0x00 and finishes" {
    // The first flushed byte is the decoder's required 0x00 initialization
    // byte ("Range Decoder": the first byte must be zero).
    var out: [16]u8 = undefined;
    var enc: Encoder = .init(&out);
    var enc_prob: u16 = 0x400;
    enc.encodeBit(&enc_prob, 0);
    enc.finish();
    try testing.expect(enc.pos >= 5);
    try testing.expectEqual(@as(u8, 0), out[0]);
    var dec: range.Decoder = try .init(out[0..enc.pos]);
    var dec_prob: u16 = 0x400;
    try testing.expectEqual(@as(u32, 0), try dec.decodeBit(&dec_prob));
    try dec.finish();
}

test "range_encode: bits, trees, reverse trees, and direct bits round-trip" {
    // A mixed symbol sequence exercises every range primitive: ordinary
    // probabilities, a 6-bit normal tree (posSlot), a 5-bit reverse tree
    // (distance model), and direct bits (large-distance high bits).
    var out: [256]u8 = undefined;
    var enc: Encoder = .init(&out);
    var probs: [64]u16 = @splat(0x400);
    var tree_probs: [64]u16 = @splat(0x400);
    var reverse_probs: [32]u16 = @splat(0x400);
    const direct_value: u32 = 0b1011_0010_1100_0111;

    var seed: u32 = 0x1234_5678;
    var i: usize = 0;
    while (i < 64) : (i += 1) {
        seed = seed *% 1_664_525 +% 1_013_904_223;
        const bit = (seed >> 31) & 1;
        enc.encodeBit(&probs[i % probs.len], bit);
    }
    const slot: u32 = 63;
    enc.encodeBitTree(tree_probs[0..], 6, slot);
    const reduced: u32 = 17;
    enc.encodeBitTreeReverse(reverse_probs[0..], 5, reduced);
    enc.encodeDirectBits(direct_value, 16);
    enc.finish();

    var dec: range.Decoder = try .init(out[0..enc.pos]);
    probs = @splat(0x400);
    seed = 0x1234_5678;
    i = 0;
    while (i < 64) : (i += 1) {
        seed = seed *% 1_664_525 +% 1_013_904_223;
        const want = (seed >> 31) & 1;
        try testing.expectEqual(want, try dec.decodeBit(&probs[i % probs.len]));
    }
    tree_probs = @splat(0x400);
    try testing.expectEqual(slot, try dec.decodeBitTree(tree_probs[0..], 6));
    reverse_probs = @splat(0x400);
    try testing.expectEqual(reduced, try dec.decodeBitTreeReverse(reverse_probs[0..], 5));
    try testing.expectEqual(direct_value, try dec.decodeDirectBits(16));
    try dec.finish();
}

test "range_encode: an overflowing slice is reported, and full stays true" {
    // The chunk fallback signal: once the fixed slice fills, emit drops
    // bytes and `full` reports it; the encoder never writes past `out`.
    var out = [_]u8{ 0xaa, 0xaa, 0xaa, 0xaa };
    var enc: Encoder = .init(&out);
    var prob: u16 = 0x400;
    var i: usize = 0;
    while (i < 32) : (i += 1) enc.encodeBit(&prob, 1);
    enc.finish();
    try testing.expect(enc.overflow);
    try testing.expect(enc.full());
    try testing.expectEqual(@as(usize, 4), enc.pos);
}

test "range_encode: empty output slice reports overflow on the first byte" {
    var enc: Encoder = .init(&.{});
    var prob: u16 = 0x400;
    enc.encodeBit(&prob, 0);
    enc.finish();
    try testing.expect(enc.overflow);
    try testing.expectEqual(@as(usize, 0), enc.pos);
}
