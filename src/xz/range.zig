//! The LZMA range decoder (`docs/specs/lzma-specification.txt`, "Range
//! Decoder"): the 5-byte initialization, Normalize, DecodeBit, the binary bit
//! trees (normal and reverse), and DecodeDirectBits.
//!
//! The decoder runs over one LZMA chunk's compressed bytes (an LZMA2 chunk is
//! self-contained, compressed size 1..65536); a read past the slice is
//! `CompressedSizeMismatch`, and `finish` checks the two end conditions the
//! spec states: `Code == 0` (`CorruptInput` otherwise) and every chunk byte
//! consumed (`CompressedSizeMismatch` otherwise).
//!
//! The spec's `Corrupted` flag is ignored, as the spec requires for output
//! compatibility ("another LZMA Decoder implementations must also ignore the
//! value of the Corrupted variable"); the hard error is the nonzero first
//! byte of the 5-byte initialization, which is `InvalidRangeCode`.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const readInt = @import("../internal/root.zig").int.big.readInt;

/// `kTopValue` (the spec's Normalize threshold): the Range value before each
/// bit decode is at least this.
pub const top_value: u32 = 1 << 24;

/// The 5 initialization bytes: one 0x00 byte, then the 32-bit big-endian Code.
pub const init_len = 5;

pub const InitError = error{ InvalidRangeCode, CompressedSizeMismatch };
pub const StepError = error{CompressedSizeMismatch};
pub const FinishError = error{ CompressedSizeMismatch, CorruptInput };

pub const Decoder = struct {
    /// The range coder's `Range`, initialized to 0xFFFFFFFF.
    range: u32,
    /// The range coder's `Code`, the big-endian 32 bits after the 0x00 byte.
    code: u32,
    /// The chunk's compressed bytes (the full compressed size, 5-byte
    /// initialization included).
    input: []const u8,
    /// How many of `input`'s bytes the decoder has consumed.
    pos: usize,

    /// Read the 5-byte initialization from a chunk's compressed data.
    /// `input.len < 5` cannot hold the initialization: `CompressedSizeMismatch`.
    /// A first byte other than 0x00 is `InvalidRangeCode` (the spec: "the
    /// LZMA Decoder must stop decoding and report error").
    pub fn init(input: []const u8) InitError!Decoder {
        if (input.len < init_len) return error.CompressedSizeMismatch;
        if (input[0] != 0) return error.InvalidRangeCode;
        return .{
            .range = 0xffff_ffff,
            .code = readInt(u32, input[1..5]),
            .input = input,
            .pos = init_len,
        };
    }

    /// `CRangeDecoder::Normalize`: when `Range < kTopValue`, shift both left
    /// eight bits and shift the next input byte into `Code`. Running out of
    /// chunk bytes here is `CompressedSizeMismatch`.
    fn normalize(self: *Decoder) StepError!void {
        if (self.range < top_value) {
            if (self.pos == self.input.len) return error.CompressedSizeMismatch;
            self.range <<= 8;
            self.code = (self.code << 8) | self.input[self.pos];
            self.pos += 1;
        }
    }

    /// `CRangeDecoder::DecodeBit`: decode one bit with the 11-bit probability
    /// model at `prob`, updating `prob` (11-bit counters in a `u16`) and
    /// normalizing. Returns 0 or 1.
    pub fn decodeBit(self: *Decoder, prob: *u16) StepError!u32 {
        const v: u32 = prob.*;
        const bound: u32 = (self.range >> 11) * v;
        if (self.code < bound) {
            prob.* = @intCast(v + ((2048 - v) >> 5));
            self.range = bound;
            try self.normalize();
            return 0;
        }
        prob.* = @intCast(v - (v >> 5));
        self.code -= bound;
        self.range -= bound;
        try self.normalize();
        return 1;
    }

    /// `CBitTreeDecoder<NumBits>::Decode`: a normal tree, MSB first. `probs`
    /// has `1 << bits` counters (index 0 unused).
    pub fn decodeBitTree(self: *Decoder, probs: []u16, bits: u32) StepError!u32 {
        assert(bits <= 16);
        assert(probs.len >= @as(usize, 1) << @intCast(bits));
        var m: u32 = 1;
        var i: u32 = 0;
        while (i < bits) : (i += 1) {
            const bit = try self.decodeBit(&probs[m]);
            m = (m << 1) | bit;
        }
        return m - (@as(u32, 1) << @intCast(bits));
    }

    /// `BitTreeReverseDecode`: a reverse tree, LSB first. `probs` is the base
    /// slice; this indexes `probs[m]` with `m` starting at 1.
    pub fn decodeBitTreeReverse(self: *Decoder, probs: []u16, bits: u32) StepError!u32 {
        assert(bits <= 16);
        assert(probs.len >= @as(usize, 1) << @intCast(bits));
        var m: u32 = 1;
        var symbol: u32 = 0;
        var i: u5 = 0;
        const count: u5 = @intCast(bits);
        while (i < count) : (i += 1) {
            const bit = try self.decodeBit(&probs[m]);
            m = (m << 1) | bit;
            symbol |= bit << i;
        }
        return symbol;
    }

    /// `CRangeDecoder::DecodeDirectBits`: `num_bits` bits with fixed 0.5
    /// probability (the pseudocode's wrapping 32-bit arithmetic). The
    /// `Corrupted` flag it may set is ignored per the spec.
    pub fn decodeDirectBits(self: *Decoder, num_bits: u32) StepError!u32 {
        assert(num_bits >= 1);
        assert(num_bits <= 32);
        var res: u32 = 0;
        var left = num_bits;
        while (left > 0) : (left -= 1) {
            self.range >>= 1;
            self.code -%= self.range;
            const t: u32 = 0 -% (self.code >> 31);
            self.code +%= self.range & t;
            try self.normalize();
            res = (res << 1) | (t +% 1);
        }
        return res;
    }

    /// The end-of-chunk checks: one final Normalize (the spec's "useless
    /// byte" read at the end of the stream), `Code == 0`, and no compressed
    /// byte left over. `Range` may still need the one shift; a chunk with no
    /// byte left for it is `CompressedSizeMismatch`.
    pub fn finish(self: *Decoder) FinishError!void {
        if (self.range < top_value) {
            if (self.pos == self.input.len) return error.CompressedSizeMismatch;
            self.range <<= 8;
            self.code = (self.code << 8) | self.input[self.pos];
            self.pos += 1;
        }
        if (self.code != 0) return error.CorruptInput;
        if (self.pos != self.input.len) return error.CompressedSizeMismatch;
    }
};

// ---------------------------------------------------------------------------
// Tests. Spec: docs/specs/lzma-specification.txt, "Range Decoder",
// "The Bit Decoding with Probability Model", "The Binary Tree of bit model
// counters". The symbol-level decoding is tested in lzma.zig against a real
// compressed stream.
// ---------------------------------------------------------------------------

test "range: the 5-byte initialization checks" {
    // "Range Decoder" — the first byte must be 0x00; the next four are Code.
    try testing.expectError(error.InvalidRangeCode, Decoder.init(&[_]u8{ 1, 0, 0, 0, 0 }));
    try testing.expectError(error.InvalidRangeCode, Decoder.init(&[_]u8{ 0x80, 0, 0, 0, 0 }));
    try testing.expectError(error.CompressedSizeMismatch, Decoder.init(&[_]u8{ 0, 0, 0, 0 }));
    try testing.expectError(error.CompressedSizeMismatch, Decoder.init(""));
    const rc: Decoder = try .init(&[_]u8{ 0, 0, 0, 0, 0 });
    try testing.expectEqual(@as(u32, 0xffff_ffff), rc.range);
    try testing.expectEqual(@as(u32, 0), rc.code);
    try testing.expectEqual(@as(usize, 5), rc.pos);
    const be: Decoder = try .init(&[_]u8{ 0, 0x12, 0x34, 0x56, 0x78 });
    try testing.expectEqual(@as(u32, 0x1234_5678), be.code);
}

test "range: a zero stream decodes zero bits and finishes" {
    // With Code = 0 below every bound, DecodeBit takes symbol 0 and
    // DecodeDirectBits reads a 0. The probability counter moves toward 2048.
    var bytes: [16]u8 = @splat(0);
    var rc: Decoder = try .init(&bytes);
    var prob: u16 = 0x400;
    try testing.expectEqual(@as(u32, 0), try rc.decodeBit(&prob));
    try testing.expectEqual(@as(u16, 0x400 + ((2048 - 0x400) >> 5)), prob);
    try testing.expectEqual(@as(u32, 0), try rc.decodeDirectBits(8));
    // Fewer bytes than the decoder needs is CompressedSizeMismatch, never an
    // out-of-bounds read: enough zero bits shrink Range below kTopValue and
    // the Normalize has no byte to read.
    var small: [5]u8 = @splat(0);
    var short_rc: Decoder = try .init(&small);
    var short_prob: u16 = 0x400;
    var failed = false;
    for (0..100) |_| {
        _ = short_rc.decodeBit(&short_prob) catch {
            failed = true;
            break;
        };
    }
    try testing.expect(failed);
}

test "range: a nonzero final Code is CorruptInput" {
    // "Range Decoder" — `IsFinishedOK` is `Code == 0`. A stream whose Code
    // lands nonzero at the end is corrupt, and leftover bytes are a
    // compressed-size mismatch.
    var rc: Decoder = try .init(&[_]u8{ 0, 0, 0, 0, 1 });
    try testing.expectError(error.CorruptInput, rc.finish());
    var bytes: [6]u8 = @splat(0);
    var extra: Decoder = try .init(&bytes);
    try testing.expectError(error.CompressedSizeMismatch, extra.finish());
}
