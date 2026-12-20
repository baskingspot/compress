//! CRC-32/BZIP2, the block and stream checksum (`C:crctable.c:31+`,
//! `C:bzlib_private.h:153-172`; T §2.2.3.1).
//!
//! Parameters: polynomial `0x04C11DB7`, MSB-first (non-reflected), init
//! `0xFFFFFFFF`, xorout `0xFFFFFFFF`; the check value on `"123456789"` is
//! `0xFC891918`. The reference kernel is a 256-entry MSB-first table,
//! `crc = (crc << 8) ^ table[((crc >> 24) ^ byte) & 0xFF]`. Zig's
//! `std.hash.crc.Crc32` is the reflected ISO-HDLC parameterization, so bzip2
//! carries its own kernel.
//!
//! A block's checksum covers its decoded bytes; a stream folds the block
//! checksums with `combined = rotl32(combined, 1) ^ block_crc`
//! (`C:bzlib.c:832-835`, `C:compress.c:606-608`; T §2.2.4).

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const repeat = @import("../repeat.zig");

/// The asynchronous (unfinalized) checksum state: init `0xFFFFFFFF`,
/// update over bytes, `final` complements. The block decoder folds bytes as
/// it emits them, so the state is the raw register.
pub const Checksum = struct {
    state: u32,

    /// Start a new checksum (`C:bzlib_private.h:161`).
    pub fn init() Checksum {
        return .{ .state = initial };
    }

    /// Fold `bytes` into the checksum (`C:bzlib_private.h:167-172`).
    pub fn update(self: *Checksum, bytes: []const u8) void {
        var crc = self.state;
        for (bytes) |byte| {
            crc = (crc << 8) ^ table[((crc >> 24) ^ byte) & 0xFF];
        }
        self.state = crc;
    }

    /// Finish the checksum (`C:bzlib_private.h:165`): the complemented
    /// register.
    pub fn final(self: Checksum) u32 {
        return ~self.state;
    }
};

/// `C:bzlib_private.h:161` — the initial register value.
pub const initial: u32 = 0xFFFFFFFF;

/// The raw-register update: `crc` is the unfinalized register (init
/// `initial`, finish with `final`).
pub fn update(state: u32, bytes: []const u8) u32 {
    var crc = state;
    for (bytes) |byte| {
        crc = (crc << 8) ^ table[((crc >> 24) ^ byte) & 0xFF];
    }
    return crc;
}

/// Finish a raw-register checksum (`C:bzlib_private.h:165`).
pub fn final(state: u32) u32 {
    return ~state;
}

/// One byte of the raw-register update (`C:bzlib_private.h:167-172`).
pub inline fn updateByte(state: u32, byte: u8) u32 {
    return (state << 8) ^ table[((state >> 24) ^ byte) & 0xFF];
}

/// One-shot CRC-32/BZIP2 over `bytes`.
pub fn hash(bytes: []const u8) u32 {
    return final(update(initial, bytes));
}

/// Fold one verified block checksum into the stream's combined checksum:
/// `rotl32(combined, 1) ^ block_crc` (`C:bzlib.c:832-835`; T §2.2.4).
pub fn fold(combined: u32, block_crc: u32) u32 {
    return ((combined << 1) | (combined >> 31)) ^ block_crc;
}

/// The 256-entry table of `C:crctable.c:31+`, generated from the polynomial
/// and pinned against the reference table's entries below.
const table: [256]u32 = blk: {
    @setEvalBranchQuota(100_000);
    var result: [256]u32 = undefined;
    for (&result, 0..) |*entry, i| {
        var crc: u32 = @as(u32, @intCast(i)) << 24;
        for (0..8) |_| {
            if ((crc & 0x8000_0000) != 0) {
                crc = (crc << 1) ^ 0x04C1_1DB7;
            } else {
                crc <<= 1;
            }
        }
        entry.* = crc;
    }
    break :blk result;
};

/// Check value on `"123456789"` (`C:crctable.c`'s catalogue row; T §3 of the
/// research notes).
pub const check_value: u32 = 0xFC89_1918;

test "crc32: the reference check value" {
    // CRC-32/BZIP2 check value; the catalogue parameterization check.
    try testing.expectEqual(check_value, hash("123456789"));
}

test "crc32: the reference table's first and last rows" {
    // C:crctable.c:33-34, :98 — table[0], table[1], table[255] pin the
    // generated table to BZ2_crc32Table.
    try testing.expectEqual(@as(u32, 0x0000_0000), table[0]);
    try testing.expectEqual(@as(u32, 0x04C1_1DB7), table[1]);
    try testing.expectEqual(@as(u32, 0x0982_3B6E), table[2]);
    try testing.expectEqual(@as(u32, 0xB1F7_40B4), table[255]);
}

test "crc32: block checksums from reference streams" {
    // The "hello world\n" stream's stored BlockCRC (Go compress/bzip2
    // TestReader) and the hello-world/dsnet vectors' stored CRCs.
    try testing.expectEqual(@as(u32, 0x4EEC_E836), hash("hello world\n"));
    try testing.expectEqual(@as(u32, 0x44F7_1378), hash("hello world"));
    try testing.expectEqual(@as(u32, 0x8E9A_7706), hash("Hello, world!"));
    try testing.expectEqual(@as(u32, 0xB1F7_404B), hash(&[_]u8{0x00}));
    // C:bzlib.c:824-831 — a block of 259 'A's (RLE1 count 255, dsnet RLE1-1).
    try testing.expectEqual(@as(u32, 0xE1FA_C440), hash(repeat.repeatString("A", 259)));
}

test "crc32: combined CRC folds block checksums" {
    // T §2.2.4 — the worked example: ComputeStreamCRC([0x12345678,
    // 0xdeadcafe]) = 0xfac5660e.
    var combined: u32 = 0;
    combined = fold(combined, 0x1234_5678);
    combined = fold(combined, 0xDEAD_CAFE);
    try testing.expectEqual(@as(u32, 0xFAC5_660E), combined);

    // The two-block level-1 stream of the research notes: block CRCs
    // 0x1ed863b5 and 0xb9882fd1 combine to 0x8438e8bb.
    combined = 0;
    combined = fold(combined, 0x1ED8_63B5);
    combined = fold(combined, 0xB988_2FD1);
    try testing.expectEqual(@as(u32, 0x8438_E8BB), combined);

    // T §2.2.4 — a stream with no blocks has combined CRC zero.
    try testing.expectEqual(@as(u32, 0), fold(0, 0) ^ 0);
}

test "crc32: incremental update equals the one-shot hash" {
    const cases = [_][]const u8{
        "",
        "a",
        "123456789",
        "hello world\n",
        repeat.repeatString("\x00", 32),
    };
    for (cases) |case| {
        var check: Checksum = .init();
        for (case) |byte| {
            check.update(&[_]u8{byte});
        }
        try testing.expectEqual(hash(case), check.final());
        try testing.expectEqual(hash(case), final(update(initial, case)));
    }
}
