//! The Adler-32 kernel and the zlib container's checksum state.
//!
//! `adler32(adler, bytes)` folds `bytes` into a running Adler-32. `Checksum`
//! is the state a stream carries: the running value over the payload, fed
//! through flate's checksum hook so every payload byte is hashed once, in
//! stream order, as it crosses the codec boundary. RFC 1950's trailer is this
//! value alone, big-endian; it has no length field.
//!
//! The algorithm is `§8.2`: two sums mod 65521, s1 the sum of all bytes
//! (starting at 1) and s2 the sum of all s1 values, stored as
//! `s2*65536 + s1`. The kernel reduces every 704-byte flush (inside §8.2's
//! 5552-byte deferred-modulo bound) and folds each flush with `@Vector`
//! accumulators instead of a per-byte loop; the comments in `adler32` give
//! the arithmetic. `std.hash.Adler32` is the reference the tests check it
//! against.
//!
//! Format: docs/specs/rfc1950-zlib.txt (§2.2 the trailer, §8.2 the
//! algorithm).

const std = @import("std");
const Adler32 = std.hash.Adler32;
const testing = std.testing;

const fastmem = @import("fastmem");

const flate = @import("../flate/root.zig");
const repeat = @import("../repeat.zig");
const common = @import("common.zig");
const readInt = common.readInt;

/// §8.2's prime modulus.
const base: u32 = 65521;

/// The chunk width: one 32-byte vector per step.
const chunk_len = 32;
const Chunk = @Vector(chunk_len, u8);

/// Each u16 lane accumulates one byte column across at most this many
/// chunks. All-0xff bytes top `sum_lanes` at 255·22 = 5610 and
/// `prefix_lanes` at 255·22·23/2 = 64,515, both under 65,535.
const flush_chunks: usize = 22;

/// One flush is at most 704 bytes: the per-chunk loop is two widening adds
/// per 32 bytes, and the u32 widening, weighted sum, and modulo run here.
const nmax: usize = chunk_len * flush_chunks;

/// One u16 element per byte column, for the per-chunk sums.
const Lane16 = @Vector(chunk_len, u16);

/// One u32 element per byte column, for the widened flush arithmetic.
const Lane = @Vector(chunk_len, u32);

/// The indices 0..31: each position's weight offset within a chunk.
const lane_index: Lane = std.simd.iota(u32, chunk_len);

/// Fold `bytes` into the running value `adler` and return the new value.
/// Start from 1, the Adler-32 of no bytes (`§8.2`). Folding in pieces gives
/// the same value as one call over the whole, `adler32(1, b)` equals
/// `std.hash.Adler32.hash(b)`, and `adler32(adler, "")` returns `adler`.
pub fn adler32(adler: u32, bytes: []const u8) u32 {
    var s1: u32 = adler & 0xffff;
    var s2: u32 = adler >> 16;

    var rest = bytes;
    while (rest.len >= chunk_len) {
        // One flush of `len` bytes. Its sums are
        //
        //   s1 += Σ b_i
        //   s2 += len·s1_old + Σ (len-i)·b_i
        //
        // Byte j of chunk k has weight 32·(K-k) - j, so with `sum_lanes`
        // the per-lane byte sums and `prefix_lanes` the per-lane sums of
        // `sum_lanes` after each chunk (which count chunk k's bytes K-k
        // times), the weighted sum is 32·Σ prefix_lanes - Σ j·sum_lanes[j].
        // Two u16 adds per chunk; the widening and multiply wait for the
        // flush.
        const chunks: usize = @min(rest.len / chunk_len, flush_chunks);
        const len = chunks * chunk_len;
        const block = rest[0..len];
        defer rest = rest[len..];

        var sum_lanes: Lane16 = @splat(0);
        var prefix_lanes: Lane16 = @splat(0);
        var at: usize = 0;
        while (at < len) : (at += chunk_len) {
            const chunk: Chunk = block[at..][0..chunk_len].*;
            sum_lanes +%= @as(Lane16, chunk);
            prefix_lanes +%= sum_lanes;
        }
        const sum32: Lane = sum_lanes;
        const prefix32: Lane = prefix_lanes;
        const block_s1 = @reduce(.Add, sum32);
        const block_s2 = @reduce(.Add, prefix32) *% chunk_len -%
            @reduce(.Add, sum32 *% lane_index);
        s2 +%= block_s2 +% @as(u32, @intCast(len)) *% s1;
        s1 +%= block_s1;
        s1 %= base;
        s2 %= base;
    }
    // The under-a-chunk remainder: the RFC's per-byte form, with both mods
    // deferred to the end. Under 32 bytes cannot overflow the u32 sums:
    // 31 bytes of 0xff give s2 under 2.5 million, far under 2^32, so one
    // mod each suffices.
    for (rest) |byte| {
        s1 +%= byte;
        s2 +%= s1;
    }
    s1 %= base;
    s2 %= base;
    return s1 | (s2 << 16);
}

/// The container's checksum state: the running Adler-32 of a stream's
/// payload, folded through flate's checksum hook as bytes cross the codec
/// boundary, each byte once and in stream order. The trailer is this value
/// alone (`§2.2`); there is no size field beside it.
pub const Checksum = struct {
    /// The running digest (`§8.2`); starts at the algorithm's initial value,
    /// 1 (`§8.2`: "s1 is initialized to 1").
    adler: u32,

    /// A digest before any payload byte: the algorithm's initial value, 1.
    pub const init: Checksum = .{ .adler = 1 };

    /// Fold one contiguous payload run directly: the one-shot encoder's
    /// route over `source`, no hook indirection. The state moves exactly as
    /// `update` moves it.
    pub fn fold(self: *Checksum, bytes: []const u8) void {
        self.adler = adler32(self.adler, bytes);
    }

    /// Copy `source` into `target`, folding the bytes into the digest: the
    /// one-shot decoder's route.
    pub fn foldCopy(self: *Checksum, target: []u8, source: []const u8) void {
        fastmem.copy(u8, target[0..source.len], source);
        self.fold(source);
    }

    /// Fold one contiguous payload run: the hook's `update_fn`, called with
    /// non-empty runs in stream order (`src/flate/Checksum.zig`).
    fn update(context: *anyopaque, bytes: []const u8) void {
        const self: *Checksum = @ptrCast(@alignCast(context));
        self.fold(bytes);
    }

    /// The flate checksum hook over this state. `flate.Writer.Checksum` and
    /// `flate.Reader.Checksum` name the same type, so one value serves both
    /// layers.
    pub fn hook(self: *Checksum) flate.Writer.Checksum {
        return .{ .context = self, .update_fn = update };
    }

    /// The final trailer value (`§2.2`). An empty payload folds to the
    /// kernel's initial value, 1 (`§8.2`).
    pub fn final(self: *const Checksum) u32 {
        return self.adler;
    }
};

// ---------------------------------------------------------------------------
// Tests. Spec: docs/specs/rfc1950-zlib.txt §2.2 (the trailer value),
// §8.2 (the algorithm and the deferred modulo), §9 (the sample). std's
// `Adler32` is the reference the vector kernel is checked against.
// ---------------------------------------------------------------------------

test "adler32: the standard check values" {
    // RFC 1950 §9's sample is the per-byte form; these are the values every
    // Adler-32 description pins. `Wikipedia` is the canonical check value
    // (0x11E60398); `Hello world\n` is the value std's own zlib test stream
    // carries big-endian as the bytes `1c f2 04 47`; `123456789` is the
    // companion check value to the RFC's sample table.
    try testing.expectEqual(@as(u32, 0x11E60398), Adler32.hash("Wikipedia"));
    try testing.expectEqual(@as(u32, 0x1CF20447), Adler32.hash("Hello world\n"));
    try testing.expectEqual(@as(u32, 0x091E01DE), Adler32.hash("123456789"));
    // The kernel under test agrees, through its own continuation boundary.
    try testing.expectEqual(@as(u32, 0x11E60398), adler32(1, "Wikipedia"));
    try testing.expectEqual(@as(u32, 0x091E01DE), adler32(1, "123456789"));
    // §8.2 — s1 starts at 1, so the empty sequence hashes to the initial
    // state, and the kernel with it is the identity on empty input.
    try testing.expectEqual(@as(u32, 1), Adler32.hash(""));
    try testing.expectEqual(@as(u32, 1), adler32(1, ""));
}

test "adler32: the vector kernel agrees with std over a length sweep" {
    // Every flush trip count and every tail length: deterministic bytes,
    // lengths 0 through nmax + one chunk + one byte. The worst-wrap case
    // rides along: all-0xff bytes at the same lengths.
    var bytes: [nmax + chunk_len + 1]u8 = undefined;
    var rng: std.Random.DefaultPrng = .init(0x5EED);
    rng.random().bytes(&bytes);
    for (0..bytes.len + 1) |len| {
        try testing.expectEqual(Adler32.hash(bytes[0..len]), adler32(1, bytes[0..len]));
    }
    fastmem.set(u8, &bytes, 0xff);
    var len: usize = 0;
    while (len <= bytes.len) : (len += chunk_len) {
        try testing.expectEqual(Adler32.hash(bytes[0..len]), adler32(1, bytes[0..len]));
    }
}

test "adler32: the wrapper is a continuation of the kernel" {
    // `adler32(adler, bytes)` continues a digest, with the initial value 1
    // standing for "no bytes yet" (libdeflate's signature). The identity
    // `adler32(1, b) == Adler32.hash(b)` is what the one-shot encoder relies
    // on.
    const bytes = repeat.repeatString("the quick brown fox jumps over the lazy dog. ", 20);
    try testing.expectEqual(Adler32.hash(bytes), adler32(1, bytes));
    try testing.expectEqual(
        adler32(1, bytes),
        adler32(adler32(1, bytes[0..7]), bytes[7..]),
    );
}

test "adler32: incremental runs equal one pass" {
    // The streaming layers fold runs as bytes cross the codec boundary: the
    // digest must be independent of where the runs are cut, including across
    // the flush boundary.
    const bytes = repeat.repeatString("the quick brown fox jumps over the lazy dog. ", 300);
    try testing.expect(bytes.len > nmax);
    const whole = Adler32.hash(bytes);
    try testing.expectEqual(whole, adler32(1, bytes));
    var state: u32 = 1;
    var at: usize = 0;
    while (at < bytes.len) : (at += 37) {
        state = adler32(state, bytes[at..][0..@min(37, bytes.len - at)]);
    }
    try testing.expectEqual(whole, state);

    // The same through the container's own state and hook: runs in order,
    // each byte once.
    var checksum: Checksum = .init;
    const hook = checksum.hook();
    at = 0;
    while (at < bytes.len) : (at += nmax - 1) {
        hook.update(bytes[at..][0..@min(nmax - 1, bytes.len - at)]);
    }
    try testing.expectEqual(whole, checksum.final());
}

test "adler32: the streaming accounting through a container trailer" {
    // The state the container reads at the clean end: the trailer of a
    // stream is this value, big-endian (`§2.2`).
    const encode = @import("encode.zig");
    var checksum: Checksum = .init;
    const hook = checksum.hook();
    const bytes = repeat.repeatString("checksums ride the codec boundary ", 8);
    hook.update(bytes[0..100]);
    hook.update(bytes[100..]);
    var trailer: [encode.trailer_len]u8 = undefined;
    encode.writeTrailer(&trailer, checksum.final());
    try testing.expectEqual(
        Adler32.hash(bytes),
        readInt(u32, &trailer),
    );
}
