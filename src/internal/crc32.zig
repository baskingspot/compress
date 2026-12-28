//! The CRC-32 kernel shared by the gzip and xz containers: ISO 3309,
//! reflected polynomial 0xEDB88320, complement in and out. On aarch64 with
//! the `crc` feature it uses the CRC32 instructions; on x86_64 with PCLMUL
//! it uses the carry-less folding path; elsewhere the slice-by-16 tables.
//! The tests pin every path against std.
//!
//! `crc32(crc, bytes)` is the whole interface: the conditioning is inside, so
//! `crc32(0, bytes)` equals std's `@"CRC-32/ISO-HDLC"`, `crc32(crc, "")` is
//! `crc` unchanged, and incremental calls chain. RFC 1952 §8 and
//! `xz-file-format.txt` §6 both define this exact CRC; the containers keep
//! their own state and wire framing, the kernel lives here.
//!
//! x86's SSE4.2 crc32 instruction is the Castagnoli polynomial, not this one;
//! the PCLMUL path is the folding kernel from Intel's crc32_pclmulqdq (as in
//! zlib-ng). `foldCopyRaw` is the fused copy-and-fold form.
//!
//! std's CRC-32 stays in the tests as the reference.

const std = @import("std");
const assert = std.debug.assert;
const std_crc32 = std.hash.crc.@"CRC-32/ISO-HDLC";
const testing = std.testing;
const builtin = @import("builtin");

const fastmem = @import("fastmem");

const int = @import("int.zig");
const readInt = int.little.readInt;
const writeInt = int.little.writeInt;

/// The aarch64 CRC32 instructions compute the reflected ISO 3309 CRC
/// directly: crc32x folds an 8-byte little-endian word, then the sized tail.
const has_arm_crc = builtin.cpu.arch == .aarch64 and
    builtin.cpu.features.isEnabled(@backingInt(std.Target.aarch64.Feature.crc));

/// x86 has no instruction for this polynomial: SSE4.2 crc32 is Castagnoli.
/// The PCLMULQDQ fold (Intel's crc32_pclmulqdq, as in zlib-ng) is the x86
/// hardware path.
const has_x86_pclmul = builtin.cpu.arch == .x86_64 and
    builtin.cpu.features.isEnabled(@backingInt(std.Target.x86.Feature.pclmul));

inline fn hwCrc32x(crc: u32, value: u64) u32 {
    return asm ("crc32x %[out:w], %[crc:w], %[value:x]"
        : [out] "=r" (-> u32),
        : [crc] "r" (crc),
          [value] "r" (value),
    );
}

inline fn hwCrc32w(crc: u32, value: u32) u32 {
    return asm ("crc32w %[out:w], %[crc:w], %[value:w]"
        : [out] "=r" (-> u32),
        : [crc] "r" (crc),
          [value] "r" (value),
    );
}

inline fn hwCrc32h(crc: u32, value: u16) u32 {
    return asm ("crc32h %[out:w], %[crc:w], %[value:w]"
        : [out] "=r" (-> u32),
        : [crc] "r" (crc),
          [value] "r" (value),
    );
}

inline fn hwCrc32b(crc: u32, value: u8) u32 {
    return asm ("crc32b %[out:w], %[crc:w], %[value:w]"
        : [out] "=r" (-> u32),
        : [crc] "r" (crc),
          [value] "r" (value),
    );
}

/// The reflected polynomial (ISO 3309), bit-reversed for the LSB-first shift.
const poly: u32 = 0xEDB8_8320;

/// The slice width: sixteen bytes per step, sixteen tables (16 KiB).
pub const slice_count = 16;

/// The slice-by-16 tables. `tables[0]` is RFC 1952 §8's sample table (the
/// CRC of the single byte); `tables[k][x]` is the CRC of the byte `x`
/// followed by `k` zero bytes, by the recurrence
/// `tables[k+1][x] = (tables[k][x] >> 8) ^ tables[0][tables[k][x] & 0xff]`.
/// Stepping the state sixteen bytes at once is then sixteen *independent*
/// table loads xor'd together — the serial bytewise chain is gone.
const tables: [slice_count][256]u32 = blk: {
    @setEvalBranchQuota(200_000);
    var t: [slice_count][256]u32 = undefined;
    for (0..256) |i| {
        var c: u32 = @intCast(i);
        for (0..8) |_| {
            c = if (c & 1 != 0) (c >> 1) ^ poly else c >> 1;
        }
        t[0][i] = c;
    }
    for (1..slice_count) |k| {
        for (0..256) |i| {
            t[k][i] = (t[k - 1][i] >> 8) ^ t[0][t[k - 1][i] & 0xff];
        }
    }
    break :blk t;
};

// The table construction and the fold are pinned at comptime against the
// check value (RFC 1952 §8, xz-file-format.txt §6). The 17-byte pin crosses
// one full slice plus a one-byte tail.
comptime {
    assert(tables[0][0x01] == 0x7707_3096);
    assert((foldRawSoftware(0xffff_ffff, "123456789") ^ 0xffff_ffff) == 0xCBF4_3926);
    assert((foldRawSoftware(0xffff_ffff, "123456789ABCDEFGH") ^ 0xffff_ffff) ==
        std_crc32.hash("123456789ABCDEFGH"));
}

/// Fold `bytes` into the raw running state (the complemented-running
/// convention: the state starts at `0xffff_ffff` and `final()` complements
/// it). Exactly the state transition of std's bytewise CRC-32 `update`.
/// Public so a container holding the raw state (gzip's `Checksum`) can fold
/// directly; a caller holding a digest uses `crc32`.
pub fn foldRaw(raw: u32, bytes: []const u8) u32 {
    if (comptime has_arm_crc) {
        return foldRawHw(raw, bytes);
    }
    if (comptime has_x86_pclmul) {
        return foldRawPclmul(raw, bytes);
    }
    return foldRawSoftware(raw, bytes);
}

/// Copy `source` into `target` and fold it into the raw CRC state in one
/// pass. `target.len` must be at least `source.len` (asserted) and the two
/// must not overlap. The hardware paths store each loaded word as they fold
/// it; software targets copy then fold.
pub fn foldCopyRaw(raw: u32, target: []u8, source: []const u8) u32 {
    assert(target.len >= source.len);
    if (comptime has_arm_crc) return foldCopyRawArm(raw, target, source);
    if (comptime has_x86_pclmul) return foldCopyRawPclmul(raw, target, source);
    fastmem.copy(u8, target[0..source.len], source);
    return foldRawSoftware(raw, source);
}

fn foldCopyRawArm(raw: u32, target: []u8, source: []const u8) u32 {
    var crc = raw;
    var rest = source;
    var at: usize = 0;
    while (rest.len >= 32) {
        const block: [32]u8 = rest[0..32].*;
        target[at..][0..32].* = block;
        crc = hwCrc32x(crc, readInt(u64, block[0..8]));
        crc = hwCrc32x(crc, readInt(u64, block[8..16]));
        crc = hwCrc32x(crc, readInt(u64, block[16..24]));
        crc = hwCrc32x(crc, readInt(u64, block[24..32]));
        at += 32;
        rest = rest[32..];
    }
    while (rest.len >= 8) {
        const value = readInt(u64, rest[0..8]);
        writeInt(u64, target[at..][0..8], value);
        crc = hwCrc32x(crc, value);
        at += 8;
        rest = rest[8..];
    }
    if (rest.len >= 4) {
        const value = readInt(u32, rest[0..4]);
        writeInt(u32, target[at..][0..4], value);
        crc = hwCrc32w(crc, value);
        at += 4;
        rest = rest[4..];
    }
    if (rest.len >= 2) {
        const value = readInt(u16, rest[0..2]);
        writeInt(u16, target[at..][0..2], value);
        crc = hwCrc32h(crc, value);
        at += 2;
        rest = rest[2..];
    }
    if (rest.len >= 1) {
        target[at] = rest[0];
        crc = hwCrc32b(crc, rest[0]);
    }
    return crc;
}

/// The hardware fold: one instruction per eight-byte word, then the sized
/// tail. The state is the same raw complemented state the tables fold.
fn foldRawHw(raw: u32, bytes: []const u8) u32 {
    var crc = raw;
    var rest = bytes;
    while (rest.len >= 8) {
        crc = hwCrc32x(crc, readInt(u64, rest[0..8]));
        rest = rest[8..];
    }
    if (rest.len >= 4) {
        crc = hwCrc32w(crc, readInt(u32, rest[0..4]));
        rest = rest[4..];
    }
    if (rest.len >= 2) {
        crc = hwCrc32h(crc, readInt(u16, rest[0..2]));
        rest = rest[2..];
    }
    if (rest.len >= 1) crc = hwCrc32b(crc, rest[0]);
    return crc;
}

const Vec = @Vector(2, u64);
const vec_zero: Vec = @splat(0);
const fold4_const: Vec = .{ 0x0000_0001_c6e4_1596, 0x0000_0001_5444_2bd4 };
const fold1_const: Vec = .{ 0x0000_0000_ccaa_009e, 0x0000_0001_7519_97d0 };
const barrett_const: Vec = .{ 0xb4e5_b025_f701_1641, 0x0000_0001_db71_0640 };

inline fn clmul(a: Vec, b: Vec, comptime imm: u8) Vec {
    return switch (imm) {
        0x00 => asm ("movdqa %[a], %[out]\n\tpclmulqdq $0x00, %[b], %[out]"
            : [out] "=&x" (-> Vec),
            : [a] "x" (a),
              [b] "x" (b),
        ),
        0x01 => asm ("movdqa %[a], %[out]\n\tpclmulqdq $0x01, %[b], %[out]"
            : [out] "=&x" (-> Vec),
            : [a] "x" (a),
              [b] "x" (b),
        ),
        0x10 => asm ("movdqa %[a], %[out]\n\tpclmulqdq $0x10, %[b], %[out]"
            : [out] "=&x" (-> Vec),
            : [a] "x" (a),
              [b] "x" (b),
        ),
        else => @compileError("clmul immediate must be 0x00, 0x01, or 0x10"),
    };
}

inline fn loadVec(bytes: []const u8, offset: usize) Vec {
    return @bitCast(bytes[offset..][0..16].*);
}

/// The four 128-bit accumulators of the PCLMUL fold, and the state shifts
/// that move each 64-byte block across them.
const PclmulFold = struct {
    c0: Vec,
    c1: Vec,
    c2: Vec,
    c3: Vec,

    inline fn fold1(self: *PclmulFold) void {
        const low = clmul(self.c0, fold4_const, 0x01);
        const high = clmul(self.c0, fold4_const, 0x10);
        self.c0 = self.c1;
        self.c1 = self.c2;
        self.c2 = self.c3;
        self.c3 = low ^ high;
    }

    inline fn fold2(self: *PclmulFold) void {
        const low0 = clmul(self.c0, fold4_const, 0x01);
        const high0 = clmul(self.c0, fold4_const, 0x10);
        const low1 = clmul(self.c1, fold4_const, 0x01);
        const high1 = clmul(self.c1, fold4_const, 0x10);
        self.c0 = self.c2;
        self.c1 = self.c3;
        self.c2 = low0 ^ high0;
        self.c3 = low1 ^ high1;
    }

    inline fn fold3(self: *PclmulFold) void {
        const low0 = clmul(self.c0, fold4_const, 0x01);
        const high0 = clmul(self.c0, fold4_const, 0x10);
        const low1 = clmul(self.c1, fold4_const, 0x01);
        const high1 = clmul(self.c1, fold4_const, 0x10);
        const low2 = clmul(self.c2, fold4_const, 0x01);
        const high2 = clmul(self.c2, fold4_const, 0x10);
        self.c0 = self.c3;
        self.c1 = low0 ^ high0;
        self.c2 = low1 ^ high1;
        self.c3 = low2 ^ high2;
    }

    inline fn fold4(self: *PclmulFold) void {
        const low0 = clmul(self.c0, fold4_const, 0x01);
        const high0 = clmul(self.c0, fold4_const, 0x10);
        const low1 = clmul(self.c1, fold4_const, 0x01);
        const high1 = clmul(self.c1, fold4_const, 0x10);
        const low2 = clmul(self.c2, fold4_const, 0x01);
        const high2 = clmul(self.c2, fold4_const, 0x10);
        const low3 = clmul(self.c3, fold4_const, 0x01);
        const high3 = clmul(self.c3, fold4_const, 0x10);
        self.c0 = low0 ^ high0;
        self.c1 = low1 ^ high1;
        self.c2 = low2 ^ high2;
        self.c3 = low3 ^ high3;
    }

    /// Fold the four accumulators into `c3` and reduce the 128-bit state
    /// to the 32-bit raw CRC (the complement convention the tables use).
    inline fn finish(self: *PclmulFold) u32 {
        const low0 = clmul(self.c0, fold1_const, 0x01);
        const high0 = clmul(self.c0, fold1_const, 0x10);
        self.c1 ^= low0 ^ high0;
        const low1 = clmul(self.c1, fold1_const, 0x01);
        const high1 = clmul(self.c1, fold1_const, 0x10);
        self.c2 ^= low1 ^ high1;
        const low2 = clmul(self.c2, fold1_const, 0x01);
        const high2 = clmul(self.c2, fold1_const, 0x10);
        self.c3 ^= low2 ^ high2;

        // Barrett reduction keeps only the middle 32 bits of the second
        // product; the first product feeds the polynomial multiply.
        const tmp0 = clmul(self.c3, barrett_const, 0x00);
        const tmp1 = clmul(tmp0, barrett_const, 0x10);
        const words: [2]u64 = @bitCast(tmp1);
        const kept: Vec = @bitCast(Vec{ 0, words[1] & 0xffff_ffff });
        const xored = kept ^ self.c3;
        const res_a = clmul(xored, barrett_const, 0x01);
        const res_b = clmul(res_a, barrett_const, 0x10);
        const out: [4]u32 = @bitCast(res_b);
        return out[2];
    }
};

/// The x86 fold: full sixteen-byte blocks through PCLMULQDQ, then the
/// final under-sixteen tail through the tables. The kernel expects the
/// public (digest-like) state, so it is complemented in and out.
fn foldRawPclmul(raw: u32, bytes: []const u8) u32 {
    var unused: [0]u8 = .{};
    return foldPclmul(false, raw, &unused, bytes);
}

fn foldCopyRawPclmul(raw: u32, target: []u8, source: []const u8) u32 {
    return foldPclmul(true, raw, target, source);
}

inline fn storeVec(dst: []u8, offset: usize, value: Vec) void {
    const bytes: [16]u8 = @bitCast(value);
    dst[offset..][0..16].* = bytes;
}

fn foldPclmul(comptime copy: bool, raw: u32, target: []u8, bytes: []const u8) u32 {
    if (bytes.len < 16) {
        if (copy) fastmem.copy(u8, target[0..bytes.len], bytes);
        return foldRawSoftware(raw, bytes);
    }
    const public_crc = raw ^ 0xffff_ffff;
    var src = bytes;
    var dst = target;
    var len = bytes.len;
    var state: PclmulFold = .{
        .c0 = .{ 0x9db4_2487, 0 },
        .c1 = vec_zero,
        .c2 = vec_zero,
        .c3 = vec_zero,
    };

    if (public_crc != 0) {
        // Seed the initial state by consuming the first block with the CRC.
        len -= 16;
        const t0 = loadVec(src, 0);
        if (copy) storeVec(dst, 0, t0);
        src = src[16..];
        if (copy) dst = dst[16..];
        state.fold1();
        state.c3 ^= t0 ^ @as(Vec, @bitCast(@as(u128, public_crc)));
    }

    while (len >= 64) {
        len -= 64;
        const t0 = loadVec(src, 0);
        const t1 = loadVec(src, 16);
        const t2 = loadVec(src, 32);
        const t3 = loadVec(src, 48);
        if (copy) {
            storeVec(dst, 0, t0);
            storeVec(dst, 16, t1);
            storeVec(dst, 32, t2);
            storeVec(dst, 48, t3);
            dst = dst[64..];
        }
        src = src[64..];
        state.fold4();
        state.c0 ^= t0;
        state.c1 ^= t1;
        state.c2 ^= t2;
        state.c3 ^= t3;
    }

    if (len >= 48) {
        len -= 48;
        const t0 = loadVec(src, 0);
        const t1 = loadVec(src, 16);
        const t2 = loadVec(src, 32);
        if (copy) {
            storeVec(dst, 0, t0);
            storeVec(dst, 16, t1);
            storeVec(dst, 32, t2);
            dst = dst[48..];
        }
        src = src[48..];
        state.fold3();
        state.c1 ^= t0;
        state.c2 ^= t1;
        state.c3 ^= t2;
    } else if (len >= 32) {
        len -= 32;
        const t0 = loadVec(src, 0);
        const t1 = loadVec(src, 16);
        if (copy) {
            storeVec(dst, 0, t0);
            storeVec(dst, 16, t1);
            dst = dst[32..];
        }
        src = src[32..];
        state.fold2();
        state.c2 ^= t0;
        state.c3 ^= t1;
    } else if (len >= 16) {
        len -= 16;
        const t0 = loadVec(src, 0);
        if (copy) {
            storeVec(dst, 0, t0);
            dst = dst[16..];
        }
        src = src[16..];
        state.fold1();
        state.c3 ^= t0;
    }

    const crc = state.finish();
    if (copy) fastmem.copy(u8, dst[0..src.len], src);
    return foldRawSoftware(crc, src);
}

/// The table fold, sixteen bytes per step; the tail under sixteen bytes
/// steps bytewise. Kept separate so the tests check it against the hardware
/// path and std on every target.
fn foldRawSoftware(raw: u32, bytes: []const u8) u32 {
    var crc = raw;
    var rest = bytes;
    while (rest.len >= slice_count) {
        // The first four bytes xor into the state (its four bytes leave over
        // the next four steps); the other twelve enter as independent terms.
        const w0 = readInt(u32, rest[0..4]);
        const w1 = readInt(u32, rest[4..8]);
        const w2 = readInt(u32, rest[8..12]);
        const w3 = readInt(u32, rest[12..16]);
        crc ^= w0;
        crc = tables[15][crc & 0xff] ^ tables[14][(crc >> 8) & 0xff] ^
            tables[13][(crc >> 16) & 0xff] ^ tables[12][crc >> 24] ^
            tables[11][w1 & 0xff] ^ tables[10][(w1 >> 8) & 0xff] ^
            tables[9][(w1 >> 16) & 0xff] ^ tables[8][w1 >> 24] ^
            tables[7][w2 & 0xff] ^ tables[6][(w2 >> 8) & 0xff] ^
            tables[5][(w2 >> 16) & 0xff] ^ tables[4][w2 >> 24] ^
            tables[3][w3 & 0xff] ^ tables[2][(w3 >> 8) & 0xff] ^
            tables[1][(w3 >> 16) & 0xff] ^ tables[0][w3 >> 24];
        rest = rest[slice_count..];
    }
    for (rest) |byte| {
        crc = tables[0][(crc ^ byte) & 0xff] ^ (crc >> 8);
    }
    return crc;
}

/// Continue a CRC-32: returns the digest of the bytes `crc` summarizes (a
/// previous result, or 0 to start) followed by `bytes`. `crc32(0, b)` equals
/// std's `hash(b)`, and `crc32(crc, "")` is `crc`. gzip uses it for FHCRC;
/// xz uses it for the Stream Header, Block Header, Index, and Footer CRCs.
pub fn crc32(crc: u32, bytes: []const u8) u32 {
    // The digest is the complemented raw state, so the raw state behind a
    // digest `d` is `d ^ 0xffff_ffff` — complement in, fold, complement out.
    return foldRaw(crc ^ 0xffff_ffff, bytes) ^ 0xffff_ffff;
}

// ---------------------------------------------------------------------------
// Tests. Spec: RFC 1952 §8 (the sample table and update),
// xz-file-format.txt §6 (the same CRC-32 and CRC-64 sample code). std's
// CRC-32 is the reference for the slice-by-16 kernel.
// ---------------------------------------------------------------------------

test "crc32: the standard check value" {
    // RFC 1952 §8 and xz-file-format.txt §6 — the check value every CRC-32
    // description pins: crc32("123456789") = 0xCBF43926.
    try testing.expectEqual(@as(u32, 0xCBF43926), std_crc32.hash("123456789"));
    try testing.expectEqual(@as(u32, 0xCBF43926), crc32(0, "123456789"));
}

test "crc32: the golang/go gzip golden trailer" {
    // RFC 1952 §2.3.1 — the CRC-32 of the uncompressed data. Go's gzip
    // golden "hello.txt" carries the little-endian bytes `2d 3b 08 af` for
    // "hello world\n"; read back, the value is 0xAF083B2D.
    try testing.expectEqual(@as(u32, 0xAF083B2D), std_crc32.hash("hello world\n"));
    try testing.expectEqual(@as(u32, 0xAF083B2D), crc32(0, "hello world\n"));
}

test "crc32: the empty payload and incremental runs" {
    // The digest of zero bytes, and chaining: the digest must not depend on
    // where the runs are cut, including cuts inside a sixteen-byte slice.
    try testing.expectEqual(@as(u32, 0), crc32(0, ""));
    var bytes: [311]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = @truncate(i *% 37 +% 11);
    const whole = std_crc32.hash(&bytes);
    try testing.expectEqual(whole, crc32(0, &bytes));
    var at: usize = 0;
    var crc: u32 = 0;
    while (at < bytes.len) : (at += 7) {
        crc = crc32(crc, bytes[at..][0..@min(7, bytes.len - at)]);
    }
    try testing.expectEqual(whole, crc);
}

test "crc32: slice-by-16 agrees with std over a length sweep" {
    // Every slice-loop trip count and every tail length, against the
    // reference kernel: deterministic bytes, lengths 0 through three full
    // slices plus one. The software tables are checked directly so targets
    // with the hardware path keep testing them too.
    var bytes: [3 * slice_count + 1]u8 = undefined;
    var rng: std.Random.DefaultPrng = .init(0x5EED);
    rng.random().bytes(&bytes);
    for (0..bytes.len + 1) |len| {
        const want = std_crc32.hash(bytes[0..len]);
        try testing.expectEqual(want, crc32(0, bytes[0..len]));
        const raw = foldRawSoftware(0xffff_ffff, bytes[0..len]) ^ 0xffff_ffff;
        try testing.expectEqual(want, raw);
    }
}

test "crc32: the hardware fold agrees with the software tables" {
    if (!has_arm_crc and !has_x86_pclmul) return error.SkipZigTest;
    var bytes: [1024]u8 = undefined;
    var rng: std.Random.DefaultPrng = .init(0xC0FFEE);
    rng.random().bytes(&bytes);
    for (0..bytes.len + 1) |len| {
        const raw = foldRaw(0xffff_ffff, bytes[0..len]) ^ 0xffff_ffff;
        const table = foldRawSoftware(0xffff_ffff, bytes[0..len]) ^ 0xffff_ffff;
        try testing.expectEqual(std_crc32.hash(bytes[0..len]), raw);
        try testing.expectEqual(table, raw);
    }
    // Incremental folds cut at odd offsets exercise the eight-byte tail and
    // the state carry between calls.
    var crc: u32 = 0;
    var at: usize = 0;
    while (at < bytes.len) : (at += 37) {
        crc = crc32(crc, bytes[at..][0..@min(37, bytes.len - at)]);
    }
    try testing.expectEqual(std_crc32.hash(&bytes), crc);
}

test "crc32: foldCopyRaw copies and folds in one pass" {
    var src: [1024]u8 = undefined;
    var dst: [1024]u8 = undefined;
    var rng: std.Random.DefaultPrng = .init(0xBEEF);
    rng.random().bytes(&src);
    for (0..src.len + 1) |len| {
        fastmem.set(u8, dst[0..len], 0xaa);
        const want = std_crc32.hash(src[0..len]);
        const raw = foldCopyRaw(0xffff_ffff, dst[0..len], src[0..len]) ^ 0xffff_ffff;
        try testing.expectEqual(want, raw);
        try testing.expectEqualSlices(u8, src[0..len], dst[0..len]);
    }
    // Incremental calls carry the state across chunks.
    var raw: u32 = 0xffff_ffff;
    var at: usize = 0;
    while (at < src.len) : (at += 37) {
        const take = @min(37, src.len - at);
        raw = foldCopyRaw(raw, dst[at..][0..take], src[at..][0..take]);
    }
    try testing.expectEqual(std_crc32.hash(&src), raw ^ 0xffff_ffff);
    try testing.expectEqualSlices(u8, &src, &dst);
}

test "crc32: a long fold agrees with std" {
    // Well past one slice: the length the one-shot paths fold in a call.
    const bytes = "the quick brown fox jumps over the lazy dog. ";
    var long: [bytes.len * 1024]u8 = undefined;
    for (0..1024) |i| {
        long[i * bytes.len ..][0..bytes.len].* = bytes[0..bytes.len].*;
    }
    try testing.expectEqual(std_crc32.hash(&long), crc32(0, &long));
    try testing.expectEqual(
        std_crc32.hash(&long),
        crc32(crc32(0, long[0..1000]), long[1000..]),
    );
}
