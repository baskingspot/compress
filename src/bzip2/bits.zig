//! The MSB-first bit reader for bzip2 (`C:decompress.c:43-65`,
//! `C:compress.c:72-78`; T §2.1).
//!
//! Every multi-bit integer is read with its high bit first, and every field
//! after the 4-byte stream header may begin at any bit offset. Reads are
//! strict: a read the input cannot satisfy is `error.Truncated`, never a
//! value assembled from past-the-end padding.
//!
//! The reader is also the streaming reader's bit source: `attach` continues
//! over a fresh slice of the same stream without dropping the partial byte
//! already loaded, and the absolute `u64` bit position keeps a stream past
//! 2^32 bits safe on 32-bit targets.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

/// The bit reader's error set. The framing layers compose it with their own
/// names; the streaming reader adds `ReadFailed`.
pub const Error = error{
    /// The input ended before the read did (`C:bzip2.c:529-530,620-623`;
    /// `C:bzlib.c:1204-1206`).
    Truncated,
};

/// The widest single read: the 32-bit block and combined CRCs. The 48-bit
/// magic is read byte by byte, as the reference does (`C:decompress.c:222-235,
/// 588-599`).
pub const max_read_bits: u6 = 32;

/// MSB-first bit reader over a slice.
///
/// `bits` holds the loaded-but-unconsumed bits right-aligned in its low
/// `bit_count` bits: the next wire bit is bit `bit_count - 1`. `bit_pos` is
/// the absolute bit offset of the next wire bit; `source_base` is the stream
/// byte `source[0]` holds, so `attach` can move the window.
pub const BitReader = struct {
    pub const ErrorSet = Error;

    source: []const u8,
    /// Stream byte `source[0]` is.
    source_base: u64,
    /// Next byte of `source` not yet loaded into `bits`.
    next_byte: usize,
    /// Loaded, unconsumed bits, right-aligned; the next wire bit is the top
    /// one of the low `bit_count`.
    bits: u64,
    /// Valid bits in `bits`, 0..7 between reads and up to 39 during one.
    bit_count: u7,
    /// Absolute bit offset of the next unconsumed bit.
    bit_pos: u64,

    pub fn init(source: []const u8) BitReader {
        return .{
            .source = source,
            .source_base = 0,
            .next_byte = 0,
            .bits = 0,
            .bit_count = 0,
            .bit_pos = 0,
        };
    }

    /// Bits of the stream not yet consumed: buffered bits plus the current
    /// slice's unloaded bytes.
    pub fn availableBits(self: *const BitReader) u64 {
        return (self.source_base + self.source.len) * 8 - self.bit_pos;
    }

    /// Stream bytes loaded into the accumulator (or already consumed). This
    /// is also `ceil(bit_pos / 8)`: a loaded byte the reader has only partly
    /// consumed still belongs to the stream.
    pub fn loadedBytes(self: *const BitReader) u64 {
        return self.source_base + self.next_byte;
    }

    /// The stream byte after the last bit consumed, rounded up: the byte
    /// boundary the stream ends on once the footer's CRC is read (the padding
    /// bits are inside this last byte; `C:decompress.c:601-612`).
    pub fn bytesConsumed(self: *const BitReader) u64 {
        return (self.bit_pos + 7) / 8;
    }

    /// The next `n` bits, most significant bit first (`C:decompress.c:43-65`;
    /// T §2.1). `error.Truncated` when fewer than `n` bits remain.
    pub inline fn take(self: *BitReader, n: u6) Error!u32 {
        assert(n <= max_read_bits);
        while (self.bit_count < n) {
            if (self.next_byte >= self.source.len) return error.Truncated;
            self.bits = (self.bits << 8) | self.source[self.next_byte];
            self.next_byte += 1;
            self.bit_count += 8;
        }
        const shift: u6 = @intCast(self.bit_count - n);
        const value: u32 = @intCast((self.bits >> shift) & mask(@intCast(n)));
        self.bit_count -= n;
        self.bits &= mask(self.bit_count);
        self.bit_pos += n;
        return value;
    }

    /// Continue over a fresh slice of the same stream: `base` is the stream
    /// byte `source[0]` is, and the slice must cover every byte the
    /// accumulator has not consumed. Bits already buffered stay put, so the
    /// streaming reader hands this reader a new window of its input without
    /// losing the partial byte.
    pub fn attach(self: *BitReader, source: []const u8, base: u64) void {
        const loaded = self.loadedBytes();
        assert(base <= loaded);
        assert(base + source.len >= loaded);
        self.source = source;
        self.source_base = base;
        self.next_byte = @intCast(loaded - base);
    }

    /// The low `count` bits set; `count` is 0..63.
    inline fn mask(count: u7) u64 {
        assert(count < 64);
        if (count == 0) return 0;
        return (@as(u64, 1) << @intCast(count)) - 1;
    }
};

test "bits: Go compress/bzip2's TestBitReader vector" {
    // Go:bit_reader.go and Go:bzip2_test.go TestBitReader — the reference's
    // MSB-first read sequence over eight bytes, ending exactly consumed.
    const source = [_]u8{ 0xab, 0x12, 0x34, 0x56, 0x78, 0x71, 0x3f, 0x8d };
    var br: BitReader = .init(&source);
    try testing.expectEqual(@as(u32, 1), try br.take(1));
    try testing.expectEqual(@as(u32, 0), try br.take(1));
    try testing.expectEqual(@as(u32, 1), try br.take(1));
    try testing.expectEqual(@as(u32, 11), try br.take(5));
    try testing.expectEqual(@as(u32, 0x12345678), try br.take(32));
    try testing.expectEqual(@as(u32, 14495), try br.take(15));
    try testing.expectEqual(@as(u32, 6), try br.take(3));
    try testing.expectEqual(@as(u32, 13), try br.take(6));
    try testing.expectError(error.Truncated, br.take(1));
    try testing.expectEqual(@as(u64, 0), br.availableBits());
    try testing.expectEqual(@as(u64, 8), br.bytesConsumed());
    try testing.expectEqual(@as(u64, 8), br.loadedBytes());
}

test "bits: MSB-first integers across byte boundaries" {
    // T §2.1 — the first bit read is the value's high bit. A 48-bit magic
    // read as six bytes is the reference's order.
    const source = [_]u8{ 0x31, 0x41, 0x59, 0x26, 0x53, 0x59 };
    var br: BitReader = .init(&source);
    var magic: u64 = 0;
    for (0..6) |_| magic = (magic << 8) | try br.take(8);
    try testing.expectEqual(@as(u64, 0x314159265359), magic);

    // A split read reassembles to the same value: 8 bits then 4 bits is
    // 0xABC.
    const wide = [_]u8{ 0xAB, 0xC0 };
    var split: BitReader = .init(&wide);
    const high = try split.take(8);
    const low = try split.take(4);
    try testing.expectEqual(@as(u32, 0xABC), (high << 4) | low);
    try testing.expectEqual(@as(u64, 2), split.bytesConsumed());
}

test "bits: a starved read consumes nothing and does not read padding" {
    // A read that would span the end is refused whole: a value is never
    // assembled from zero padding.
    var one: BitReader = .init(&[_]u8{0xF0});
    try testing.expectEqual(@as(u32, 0xF), try one.take(4));
    try testing.expectError(error.Truncated, one.take(5));
    // The four remaining bits are still there, and the byte boundary is the
    // one byte loaded.
    try testing.expectEqual(@as(u32, 0), try one.take(4));
    try testing.expectEqual(@as(u64, 1), one.bytesConsumed());

    var empty: BitReader = .init(&[_]u8{});
    try testing.expectError(error.Truncated, empty.take(1));
    try testing.expectEqual(@as(u64, 0), empty.availableBits());
}

test "bits: bytesConsumed is the byte boundary past the last bit" {
    // C:decompress.c:601-612 — after the footer CRC the 0..7 padding bits
    // stay in the same byte; the stream ends at ceil(bit_pos / 8).
    const source = [_]u8{ 0b1010_1010, 0b1100_0000 };
    for (0..11) |n| {
        var br: BitReader = .init(&source);
        _ = try br.take(@intCast(n));
        try testing.expectEqual(br.loadedBytes(), br.bytesConsumed());
        try testing.expectEqual((n + 7) / 8, br.bytesConsumed());
    }
}

test "bits: attach continues over a fresh slice without losing bits" {
    // The streaming reader's seam: the attached slice runs out mid-integer
    // or mid-tree, and the buffered bits survive the switch.
    const first = [_]u8{0b1010_0110};
    const rest = [_]u8{ 0b0000_1111, 0b0101_0101 };
    var br: BitReader = .init(&first);
    try testing.expectEqual(@as(u32, 0b101), try br.take(3));
    // The first slice is exhausted: simulate the streaming pull by attaching
    // the next slice starting at stream byte 1.
    br.attach(&rest, 1);
    try testing.expectEqual(@as(u32, 0b0011_0000), try br.take(8));
    try testing.expectEqual(@as(u32, 0b011110), try br.take(6));
    try testing.expectEqual(@as(u32, 0b1010), try br.take(4));
    try testing.expectEqual(@as(u32, 0b101), try br.take(3));
    try testing.expectError(error.Truncated, br.take(1));
    try testing.expectEqual(@as(u64, 3), br.bytesConsumed());
}

test "bits: the position arithmetic is 64-bit" {
    // A stream already past 2^32 bits: source_base and bit_pos are u64 and
    // only the in-slice offset narrows to usize.
    const source = [_]u8{0xA5};
    const base: u64 = (@as(u64, 1) << 32) + 7;
    var br: BitReader = .{
        .source = &source,
        .source_base = base,
        .next_byte = 0,
        .bits = 0,
        .bit_count = 0,
        .bit_pos = base * 8,
    };
    try testing.expectEqual(@as(u64, 8), br.availableBits());
    try testing.expectEqual(@as(u32, 0xA5), try br.take(8));
    try testing.expectEqual(@as(u64, base + 1), br.bytesConsumed());
    try testing.expectEqual(@as(u64, 0), br.availableBits());
}
