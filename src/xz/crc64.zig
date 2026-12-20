//! CRC-64/XZ: the xz container's CRC64 Check (`xz-file-format.txt` §3.4,
//! §6). Reflected polynomial 0xC96C5795D7870F42, complement in and out,
//! slice by 8.
//!
//! `crc64(crc, bytes)` is the whole interface: `crc64(0, bytes)` is the
//! check value stored little-endian in a Block's Check field, `crc64(crc, "")`
//! is `crc`, and incremental calls chain. std's `@"CRC-64/XZ"` is the test
//! reference.

const std = @import("std");
const assert = std.debug.assert;
const std_crc64 = std.hash.crc.@"CRC-64/XZ";
const testing = std.testing;

const readInt = @import("../internal/root.zig").int.little.readInt;

/// The reflected polynomial (§6's `poly64`), bit-reversed for the LSB-first
/// shift.
const poly: u64 = 0xC96C_5795_D787_0F42;

/// The slice width: eight bytes per step, eight tables (16 KiB).
const slice_count = 8;

/// The slice-by-8 tables: `tables[0]` is §6's sample table, `tables[k][x]`
/// is the CRC of byte `x` followed by `k` zero bytes.
const tables: [slice_count][256]u64 = blk: {
    @setEvalBranchQuota(200_000);
    var t: [slice_count][256]u64 = undefined;
    for (0..256) |i| {
        var c: u64 = @intCast(i);
        for (0..8) |_| {
            c = if (c & 1 != 0) (c >> 1) ^ poly else c >> 1;
        }
        t[0][i] = c;
    }
    for (1..slice_count) |k| {
        for (0..256) |i| {
            t[k][i] = (t[k - 1][i] >> 8) ^ t[0][byteIndex(t[k - 1][i])];
        }
    }
    break :blk t;
};

comptime {
    assert(tables[0][1] == 0xB32E_4CBE_03A7_5F6F);
    assert(crc64(0, "123456789") == 0x995D_C9BB_DF19_39FA);
    assert(crc64(0, "") == 0);
    assert(crc64(0, "Hello\nWorld!\n") == 0xCA96_3F9D_1188_2EEF);
}

/// Fold `bytes` into the raw running state (complemented-running: the state
/// starts at `0xffff_ffff_ffff_ffff`, and a digest is its complement).
fn foldRaw(raw: u64, bytes: []const u8) u64 {
    var crc = raw;
    var rest = bytes;
    while (rest.len >= slice_count) {
        crc ^= readInt(u64, rest[0..8]);
        crc = tables[7][byteIndex(crc)] ^ tables[6][byteIndex(crc >> 8)] ^
            tables[5][byteIndex(crc >> 16)] ^ tables[4][byteIndex(crc >> 24)] ^
            tables[3][byteIndex(crc >> 32)] ^ tables[2][byteIndex(crc >> 40)] ^
            tables[1][byteIndex(crc >> 48)] ^ tables[0][byteIndex(crc >> 56)];
        rest = rest[slice_count..];
    }
    for (rest) |byte| {
        crc = tables[0][byteIndex(crc ^ byte)] ^ (crc >> 8);
    }
    return crc;
}

/// One table index: the low byte of `word`, as a `usize` (the index type is
/// 32 bits wide on wasm32 and x86-linux).
fn byteIndex(word: u64) usize {
    return @intCast(word & 0xff);
}

/// Continue a CRC-64: returns the digest of the bytes `crc` summarizes (a
/// previous result, or 0 to start) followed by `bytes`. `crc64(0, b)` is the
/// Check value over `b`; `crc64(crc, "")` is `crc`.
pub fn crc64(crc: u64, bytes: []const u8) u64 {
    return foldRaw(crc ^ 0xffff_ffff_ffff_ffff, bytes) ^ 0xffff_ffff_ffff_ffff;
}

// ---------------------------------------------------------------------------
// Tests. Spec: xz-file-format.txt §3.4 (the Check field) and §6 (poly64 and
// the sample bytewise update). std's CRC-64/XZ is the reference for the
// slice-by-8 kernel.
// ---------------------------------------------------------------------------

test "crc64: the standard check value and the empty digest" {
    // xz-file-format.txt §6 — the check value every CRC-64/XZ description
    // pins: crc64("123456789") = 0x995dc9bbdf1939fa; zero bytes is 0.
    try testing.expectEqual(@as(u64, 0x995D_C9BB_DF19_39FA), std_crc64.hash("123456789"));
    try testing.expectEqual(@as(u64, 0x995D_C9BB_DF19_39FA), crc64(0, "123456789"));
    try testing.expectEqual(@as(u64, 0), crc64(0, ""));
}

test "crc64: the hello check value from the xz CLI streams" {
    // The Check field of the `"Hello\nWorld!\n"` crc64 Stream (little-endian
    // bytes `ef 2e 88 11 9d 3f 96 ca`): crc64 = 0xca963f9d11882eef.
    try testing.expectEqual(@as(u64, 0xCA96_3F9D_1188_2EEF), std_crc64.hash("Hello\nWorld!\n"));
    try testing.expectEqual(@as(u64, 0xCA96_3F9D_1188_2EEF), crc64(0, "Hello\nWorld!\n"));
}

test "crc64: slice-by-8 agrees with std over a length sweep" {
    var bytes: [3 * slice_count + 1]u8 = undefined;
    var rng: std.Random.DefaultPrng = .init(0xC0FFEE);
    rng.random().bytes(&bytes);
    for (0..bytes.len + 1) |len| {
        try testing.expectEqual(std_crc64.hash(bytes[0..len]), crc64(0, bytes[0..len]));
    }
}

test "crc64: incremental runs equal one pass" {
    var bytes: [317]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = @truncate(i *% 53 +% 7);
    const whole = std_crc64.hash(&bytes);
    try testing.expectEqual(whole, crc64(0, &bytes));
    var at: usize = 0;
    var crc: u64 = 0;
    while (at < bytes.len) : (at += 11) {
        crc = crc64(crc, bytes[at..][0..@min(11, bytes.len - at)]);
    }
    try testing.expectEqual(whole, crc);
}
