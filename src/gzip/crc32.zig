//! The gzip checksum: the `Checksum` state the container folds payload bytes
//! into, over the CRC-32 kernel shared with xz (`internal.crc32`).
//!
//! The CRC-32 is the one RFC 1952 §2.3.1 specifies: ISO 3309, reflected
//! polynomial 0xEDB88320, with pre- and post-conditioning (§8 is the RFC's
//! sample code). `Checksum` holds the raw running CRC and the byte count mod
//! 2^32 (the trailer's ISIZE), and `hook()` folds it through flate's
//! checksum hook as bytes cross the codec boundary, so each payload byte is
//! hashed once, in stream order, with no copy and no second pass.
//!
//! std's CRC-32 stays in the tests as the reference.

const std = @import("std");
const testing = std.testing;

const flate = @import("../flate/root.zig");
const internal = @import("../internal/root.zig");
const kernel = internal.crc32;
const repeat = @import("../repeat.zig");

pub const crc32 = kernel.crc32;

/// The checksum state for one member: the CRC-32 of every payload byte and the
/// payload length mod 2^32 (the trailer's ISIZE, `§2.3.1`). The container
/// folds payload bytes in through flate's checksum hook as they cross the
/// codec boundary, once each and in stream order.
pub const Checksum = struct {
    /// The raw running CRC-32 (the kernel state; `final()` carries the
    /// conditioning). Starts at the complemented-running initial value.
    raw: u32,
    /// The folded length mod 2^32 (`§2.3.1`: "the size of the original
    /// (uncompressed) input data modulo 2^32").
    len: u32,

    /// A checksum before any payload byte: the complemented-running seed and
    /// a zero length.
    pub const init: Checksum = .{ .raw = 0xffff_ffff, .len = 0 };

    /// Fold one contiguous payload run directly: the one-shot encoder's
    /// route over `source`, no hook indirection. The state's raw field and
    /// the length move exactly as `update` moves them.
    pub fn fold(self: *Checksum, bytes: []const u8) void {
        self.raw = kernel.foldRaw(self.raw, bytes);
        self.len +%= @as(u32, @truncate(bytes.len));
    }

    /// Copy `source` into `target` and fold it in the same pass: the one-shot
    /// decoder's route, so the window copy and checksum share one read.
    pub fn foldCopy(self: *Checksum, target: []u8, source: []const u8) void {
        self.raw = kernel.foldCopyRaw(self.raw, target, source);
        self.len +%= @as(u32, @truncate(source.len));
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

    /// The final trailer CRC-32 (`§2.3.1`). `final()` is the complemented
    /// digest; an empty payload folds to the RFC's empty-CRC value.
    pub fn final(self: *const Checksum) u32 {
        return self.raw ^ 0xffff_ffff;
    }
};

// ---------------------------------------------------------------------------
// Tests. Spec: docs/specs/rfc1952-gzip.txt §8 (the sample table and update),
// §2.3.1 (the trailer value). The CRC-32 kernel's own tests live in
// `src/internal/crc32.zig`; these cover the gzip `Checksum` state and hook.
// ---------------------------------------------------------------------------

test "crc32: the checksum state carries the trailer CRC-32 and ISIZE" {
    // RFC 1952 §2.3.1 — the CRC-32 of "hello world\n" and the length mod
    // 2^32; Go's gzip golden carries the little-endian bytes `2d 3b 08 af`.
    var state: Checksum = .init;
    state.fold("hello world\n");
    try testing.expectEqual(@as(u32, 0xAF083B2D), state.final());
    try testing.expectEqual(@as(u32, 12), state.len);
    try testing.expectEqual(@as(u32, 0xAF083B2D), crc32(0, "hello world\n"));
}

test "crc32: the empty payload is the RFC's empty-CRC value" {
    const empty: Checksum = .init;
    try testing.expectEqual(@as(u32, 0x0000_0000), empty.final());
    try testing.expectEqual(@as(u32, 0), empty.len);
}

test "crc32: incremental runs through the flate hook equal one pass" {
    const bytes = repeat.repeatString("the quick brown fox jumps over the lazy dog. ", 20);
    const whole = crc32(0, bytes);
    var split: Checksum = .init;
    const hook = split.hook();
    var at: usize = 0;
    while (at < bytes.len) : (at += 7) {
        hook.update(bytes[at..][0..@min(7, bytes.len - at)]);
    }
    try testing.expectEqual(whole, split.final());
    try testing.expectEqual(@as(u32, @truncate(bytes.len)), split.len);
}
