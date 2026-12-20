//! The Block Check types and their running state (`xz-file-format.txt`
//! §2.1.1.2 Check IDs, §3.4 the Check field, §6 the CRC algorithms):
//! None, CRC32, CRC64, and SHA-256.
//!
//! The four defined IDs map to `Kind`; every other ID is
//! `error.UnsupportedCheck` (the Stream Header refuses it before any Block).
//! A Block folds its original uncompressed bytes into one `State` as they are
//! decoded and compares the stored Check at the Block's end. CRC32 uses the
//! shared `internal.crc32` kernel (the same CRC as gzip), CRC64 the xz-only
//! `crc64.zig`, and SHA-256 `std.crypto.hash.sha2.Sha256`.

const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;
const assert = std.debug.assert;
const mem = std.mem;
const testing = std.testing;

const fastmem = @import("fastmem");

const internal = @import("../internal/root.zig");
const crc32 = internal.crc32;
const readInt = internal.int.little.readInt;
const crc64 = @import("crc64.zig");

pub const Kind = enum {
    none,
    crc32,
    crc64,
    sha256,

    /// Map a Check ID (the low nibble of Stream Flags byte 1,
    /// `§2.1.1.2`) to its kind. IDs 0x02, 0x03, 0x05..0x09, 0x0B..0x0F
    /// are Reserved: `UnsupportedCheck`.
    pub fn fromId(raw: u8) error{UnsupportedCheck}!Kind {
        return switch (raw) {
            0x00 => .none,
            0x01 => .crc32,
            0x04 => .crc64,
            0x0a => .sha256,
            else => error.UnsupportedCheck,
        };
    }

    /// The Check ID byte for the Stream Flags low nibble (`§2.1.1.2`).
    pub fn id(self: Kind) u8 {
        return switch (self) {
            .none => 0x00,
            .crc32 => 0x01,
            .crc64 => 0x04,
            .sha256 => 0x0a,
        };
    }

    /// The Check field size in bytes (`§2.1.1.2`'s table).
    pub fn size(self: Kind) usize {
        return switch (self) {
            .none => 0,
            .crc32 => 4,
            .crc64 => 8,
            .sha256 => 32,
        };
    }
};

/// One Block's running Check state. `init` takes the Stream's Check kind;
/// `update` folds output bytes in order; `matches` compares a stored Check
/// field of `kind.size()` bytes (little-endian CRC32/CRC64, raw SHA-256
/// digest).
pub const State = struct {
    kind: Kind,
    crc32: u32,
    crc64: u64,
    sha256: Sha256,

    pub fn init(kind: Kind) State {
        return .{
            .kind = kind,
            .crc32 = 0,
            .crc64 = 0,
            .sha256 = Sha256.init(.{}),
        };
    }

    pub fn update(self: *State, bytes: []const u8) void {
        switch (self.kind) {
            .none => {},
            .crc32 => self.crc32 = crc32.crc32(self.crc32, bytes),
            .crc64 => self.crc64 = crc64.crc64(self.crc64, bytes),
            .sha256 => self.sha256.update(bytes),
        }
    }

    /// Write the Check field (`§3.4`): little-endian CRC32/CRC64, raw
    /// SHA-256 digest, or nothing for None. `dest` must hold at least
    /// `self.kind.size()` bytes.
    pub fn writeField(self: *const State, dest: []u8) void {
        assert(dest.len >= self.kind.size());
        switch (self.kind) {
            .none => {},
            .crc32 => {
                dest[0] = @truncate(self.crc32);
                dest[1] = @truncate(self.crc32 >> 8);
                dest[2] = @truncate(self.crc32 >> 16);
                dest[3] = @truncate(self.crc32 >> 24);
            },
            .crc64 => {
                var value = self.crc64;
                var i: usize = 0;
                while (i < 8) : (i += 1) {
                    dest[i] = @truncate(value);
                    value >>= 8;
                }
            },
            .sha256 => {
                var copy = self.sha256;
                var digest: [32]u8 = undefined;
                copy.final(&digest);
                fastmem.copy(u8, dest[0..32], &digest);
            },
        }
    }

    pub fn matches(self: *const State, stored: []const u8) bool {
        assert(stored.len == self.kind.size());
        return switch (self.kind) {
            .none => true,
            .crc32 => readInt(u32, stored[0..4]) == self.crc32,
            .crc64 => readInt(u64, stored[0..8]) == self.crc64,
            .sha256 => blk: {
                var copy = self.sha256;
                var digest: [32]u8 = undefined;
                copy.final(&digest);
                break :blk mem.eql(u8, &digest, stored[0..32]);
            },
        };
    }
};

// ---------------------------------------------------------------------------
// Tests. Spec: xz-file-format.txt §2.1.1.2 (the Check ID table and sizes),
// §3.4 (the Check field), §6 (the CRC-32 and CRC-64 algorithms). The
// "Hello\nWorld!\n" values are the Check fields of the xz CLI's and Python
// lzma's crc32/crc64/sha256 streams.
// ---------------------------------------------------------------------------

test "check: the Check ID table and sizes" {
    // §2.1.1.2 — the four defined IDs; every reserved ID is refused.
    const rows = [_]struct { id: u8, kind: Kind, size: usize }{
        .{ .id = 0x00, .kind = .none, .size = 0 },
        .{ .id = 0x01, .kind = .crc32, .size = 4 },
        .{ .id = 0x04, .kind = .crc64, .size = 8 },
        .{ .id = 0x0a, .kind = .sha256, .size = 32 },
    };
    for (rows) |row| {
        const kind = try Kind.fromId(row.id);
        try testing.expectEqual(row.kind, kind);
        try testing.expectEqual(row.size, kind.size());
    }
    for ([_]u8{ 0x02, 0x03, 0x05, 0x09, 0x0b, 0x0f }) |id| {
        try testing.expectError(error.UnsupportedCheck, Kind.fromId(id));
    }
}

test "check: the empty and hello Check values" {
    // §6: empty CRC32 = 0, empty CRC64 = 0; SHA-256 of zero bytes is the
    // standard e3b0c442... digest. "Hello\nWorld!\n": CRC32 0x15a2a343
    // (LE 43 a3 a2 15), CRC64 0xca963f9d11882eef (LE ef 2e 88 11 9d 3f 96
    // ca), SHA-256 8e5935e7... (the xz CLI's check fields).
    const empty_crc32 = [_]u8{ 0, 0, 0, 0 };
    const empty_crc64 = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0 };
    const empty_sha = [_]u8{
        0xe3, 0xb0, 0xc4, 0x42, 0x98, 0xfc, 0x1c, 0x14,
        0x9a, 0xfb, 0xf4, 0xc8, 0x99, 0x6f, 0xb9, 0x24,
        0x27, 0xae, 0x41, 0xe4, 0x64, 0x9b, 0x93, 0x4c,
        0xa4, 0x95, 0x99, 0x1b, 0x78, 0x52, 0xb8, 0x55,
    };
    var st: State = .init(.none);
    st.update("Hello\nWorld!\n");
    try testing.expect(st.matches(&.{}));

    st = State.init(.crc32);
    try testing.expect(st.matches(&empty_crc32));
    st.update("Hello\nWorld!\n");
    const hello_crc32 = [_]u8{ 0x43, 0xa3, 0xa2, 0x15 };
    try testing.expect(st.matches(&hello_crc32));

    st = State.init(.crc64);
    try testing.expect(st.matches(&empty_crc64));
    st.update("Hello\nWorld!\n");
    const hello_crc64 = [_]u8{ 0xef, 0x2e, 0x88, 0x11, 0x9d, 0x3f, 0x96, 0xca };
    try testing.expect(st.matches(&hello_crc64));
    const wrong_crc64 = [_]u8{ 0xee, 0x2e, 0x88, 0x11, 0x9d, 0x3f, 0x96, 0xca };
    try testing.expect(!st.matches(&wrong_crc64));

    st = State.init(.sha256);
    try testing.expect(st.matches(&empty_sha));
    st.update("Hello\nWorld!\n");
    const hello_sha = [_]u8{
        0x8e, 0x59, 0x35, 0xe7, 0xe1, 0x33, 0x68, 0xcd,
        0x96, 0x88, 0xfe, 0x8f, 0x48, 0xa0, 0x95, 0x52,
        0x93, 0x67, 0x6a, 0x02, 0x15, 0x62, 0x58, 0x2c,
        0x7e, 0x84, 0x8d, 0xaf, 0xe1, 0x3f, 0xb0, 0x46,
    };
    try testing.expect(st.matches(&hello_sha));
}

test "check: the ID and written field agree with fromId and matches" {
    // §2.1.1.2 and §3.4: the encoder's ID and field bytes are the inverse of
    // the decoder's `fromId` and `matches`.
    for ([_]Kind{ .none, .crc32, .crc64, .sha256 }) |kind| {
        try testing.expectEqual(kind, try Kind.fromId(kind.id()));
        var st: State = .init(kind);
        st.update("Hello\nWorld!\n");
        var field: [32]u8 = undefined;
        st.writeField(&field);
        try testing.expect(st.matches(field[0..kind.size()]));
    }
    // A one-bit change in the written field is caught for every computed
    // check (None has no bytes).
    for ([_]Kind{ .crc32, .crc64, .sha256 }) |kind| {
        var st: State = .init(kind);
        st.update("Hello\nWorld!\n");
        var field: [32]u8 = undefined;
        st.writeField(&field);
        field[0] ^= 1;
        try testing.expect(!st.matches(field[0..kind.size()]));
    }
}

test "check: incremental updates equal one pass" {
    var data: [257]u8 = undefined;
    for (&data, 0..) |*byte, i| byte.* = @truncate(i *% 41 +% 3);
    for ([_]Kind{ .crc32, .crc64, .sha256 }) |kind| {
        var whole: State = .init(kind);
        whole.update(&data);
        var split: State = .init(kind);
        var at: usize = 0;
        while (at < data.len) : (at += 13) {
            split.update(data[at..][0..@min(13, data.len - at)]);
        }
        // Compare the digests through `matches`: copy the whole state's
        // digest by matching it against a state fed incrementally.
        var digest: [32]u8 = undefined;
        switch (kind) {
            .crc32 => mem.writeInt(u32, digest[0..4], whole.crc32, .little),
            .crc64 => mem.writeInt(u64, digest[0..8], whole.crc64, .little),
            .sha256 => {
                var copy = whole.sha256;
                copy.final(digest[0..32]);
            },
            .none => unreachable,
        }
        try testing.expect(split.matches(digest[0..kind.size()]));
    }
}
