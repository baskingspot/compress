//! XXH32 for the LZ4 frame format: one-shot `hash` and the incremental `State`
//! for the content checksum. Seed zero for the header and frame checksums.
//!
//! The running byte count is a `u64`, truncated to the low 32 bits in `final`
//! as the XXH32 specification requires; it never narrows with `@intCast`.
//! Buffered tail copies go through fastmem. The algorithm follows the xxHash
//! specification (v0.2.0, xxHash v0.8.3) and matches `std.hash.XxHash32` for
//! every input below 2^32 bytes (the differential test covers it).
//!
//! Format: docs/specs/lz4-frame-format.md, "Frame Descriptor — Header Checksum",
//! "General Structure — Content Checksum", "Data Blocks — Block checksum".

const std = @import("std");
const math = std.math;
const testing = std.testing;

const fastmem = @import("fastmem");

const common = @import("common.zig");
const readInt = common.readInt;

pub const prime_1: u32 = 0x9E37_79B1;
pub const prime_2: u32 = 0x85EB_CA77;
pub const prime_3: u32 = 0xC2B2_AE3D;
pub const prime_4: u32 = 0x27D4_EB2F;
pub const prime_5: u32 = 0x1656_67B1;

/// The incremental XXH32 state: four lane accumulators, the seed, the partial
/// stripe, and the total byte count.
pub const State = struct {
    total_len: u64,
    seed: u32,
    v1: u32,
    v2: u32,
    v3: u32,
    v4: u32,
    mem: [16]u8,
    mem_len: usize,

    /// Start a stream with `seed`. Zero is the frame format's seed.
    pub fn init(seed: u32) State {
        return .{
            .total_len = 0,
            .seed = seed,
            .v1 = seed +% prime_1 +% prime_2,
            .v2 = seed +% prime_2,
            .v3 = seed,
            .v4 = seed -% prime_1,
            .mem = undefined,
            .mem_len = 0,
        };
    }

    /// Fold `bytes` into the state. Chunk boundaries do not affect the digest.
    pub fn update(self: *State, bytes: []const u8) void {
        self.total_len +%= bytes.len;
        var rest = bytes;

        if (self.mem_len > 0) {
            const need = 16 - self.mem_len;
            if (rest.len < need) {
                fastmem.copy(u8, self.mem[self.mem_len..][0..rest.len], rest);
                self.mem_len += rest.len;
                return;
            }
            fastmem.copy(u8, self.mem[self.mem_len..][0..need], rest[0..need]);
            self.processStripe(&self.mem);
            self.mem_len = 0;
            rest = rest[need..];
        }

        while (rest.len >= 16) {
            self.processStripe(rest[0..16]);
            rest = rest[16..];
        }

        if (rest.len > 0) {
            fastmem.copy(u8, self.mem[0..rest.len], rest);
            self.mem_len = rest.len;
        }
    }

    fn processStripe(self: *State, stripe: *const [16]u8) void {
        self.v1 = round(self.v1, readInt(u32, stripe[0..4]));
        self.v2 = round(self.v2, readInt(u32, stripe[4..8]));
        self.v3 = round(self.v3, readInt(u32, stripe[8..12]));
        self.v4 = round(self.v4, readInt(u32, stripe[12..16]));
    }

    /// Digest the bytes folded so far. Does not modify the state.
    pub fn final(self: *const State) u32 {
        var acc: u32 = if (self.total_len < 16)
            self.seed +% prime_5
        else
            math.rotl(u32, self.v1, 1) +%
                math.rotl(u32, self.v2, 7) +%
                math.rotl(u32, self.v3, 12) +%
                math.rotl(u32, self.v4, 18);
        acc +%= @truncate(self.total_len);

        var at: usize = 0;
        while (at + 4 <= self.mem_len) : (at += 4) {
            const lane = readInt(u32, self.mem[at..][0..4]);
            acc = math.rotl(u32, acc +% lane *% prime_3, 17) *% prime_4;
        }
        while (at < self.mem_len) : (at += 1) {
            acc = math.rotl(u32, acc +% @as(u32, self.mem[at]) *% prime_5, 11) *% prime_1;
        }
        return avalanche(acc);
    }
};

inline fn round(acc: u32, lane: u32) u32 {
    return math.rotl(u32, acc +% lane *% prime_2, 13) *% prime_1;
}

inline fn avalanche(acc: u32) u32 {
    var h = acc;
    h ^= h >> 15;
    h *%= prime_2;
    h ^= h >> 13;
    h *%= prime_3;
    h ^= h >> 16;
    return h;
}

/// One-shot XXH32 of `bytes` with `seed`.
pub fn hash(seed: u32, bytes: []const u8) u32 {
    var state: State = .init(seed);
    state.update(bytes);
    return state.final();
}

test "xxh32: the specification and frame vectors" {
    // XXH32 reference vectors (note §3.2) and frame header checksum vectors
    // from docs/specs/lz4-frame-format.md, "Frame Descriptor — Header Checksum".
    try testing.expectEqual(@as(u32, 0x02CC_5D05), hash(0, ""));
    try testing.expectEqual(@as(u32, 0x550D_7456), hash(0, "a"));
    try testing.expectEqual(@as(u32, 0x32D1_53FF), hash(0, "abc"));
    try testing.expectEqual(
        @as(u32, 0xE229_3B2F),
        hash(0, "Nobody inspects the spammish repetition"),
    );
    try testing.expectEqual(@as(u32, 0x1136_4062), hash(0x1234_5678, "abc"));

    try testing.expectEqual(@as(u8, 0x82), @as(u8, @truncate(hash(0, "\x60\x40") >> 8)));
    try testing.expectEqual(@as(u8, 0xA7), @as(u8, @truncate(hash(0, "\x64\x40") >> 8)));
    try testing.expectEqual(@as(u8, 0xAD), @as(u8, @truncate(hash(0, "\x70\x40") >> 8)));
    try testing.expectEqual(
        @as(u8, 0x58),
        @as(u8, @truncate(hash(0, "\x68\x40\x0b\x00\x00\x00\x00\x00\x00\x00") >> 8)),
    );
    const dict_descriptor = "\x69\x40\x3c\x00\x00\x00\x00\x00\x00\x00\x34\x12\x00\x00";
    try testing.expectEqual(@as(u8, 0x0A), @as(u8, @truncate(hash(0, dict_descriptor) >> 8)));
}

test "xxh32: matches std.hash.XxHash32 across lengths, seeds, and chunks" {
    var data: [4096]u8 = undefined;
    var rng: std.Random.DefaultPrng = .init(0xC0FFEE);
    rng.random().bytes(&data);

    const lengths = [_]usize{
        0,   1,   2,    3,    4,    5,    7,    8,   15,  16,  17,
        31,  32,  33,   63,   64,   65,   127,  128, 129, 255, 256,
        257, 511, 1023, 1024, 1025, 4095, 4096,
    };
    const seeds = [_]u32{ 0, 1, 0x1234_5678 };
    for (seeds) |seed| {
        for (lengths) |len| {
            const bytes = data[0..len];
            const want = std.hash.XxHash32.hash(seed, bytes);
            try testing.expectEqual(want, hash(seed, bytes));

            var state: State = .init(seed);
            state.update(bytes);
            try testing.expectEqual(want, state.final());

            // One-byte chunks cross every stripe boundary.
            var byte_state: State = .init(seed);
            for (bytes) |*byte| byte_state.update(byte[0..1]);
            try testing.expectEqual(want, byte_state.final());

            // Irregular chunks, including empty updates.
            var chunk_state: State = .init(seed);
            var at: usize = 0;
            var step: usize = 1;
            while (at < bytes.len) {
                const n = @min(step, bytes.len - at);
                chunk_state.update(bytes[at..][0..n]);
                chunk_state.update("");
                at += n;
                step = (step * 7 + 3) % 37 + 1;
            }
            try testing.expectEqual(want, chunk_state.final());
            // final is repeatable and leaves the state unchanged.
            try testing.expectEqual(want, chunk_state.final());
        }
    }
}

test "xxh32: a stream longer than one stripe matches the one-shot digest" {
    var data: [65536]u8 = undefined;
    var rng: std.Random.DefaultPrng = .init(0xBEEF);
    rng.random().bytes(&data);
    var state: State = .init(0);
    var at: usize = 0;
    while (at < data.len) {
        const n = @min(4093, data.len - at);
        state.update(data[at..][0..n]);
        at += n;
    }
    try testing.expectEqual(hash(0, &data), state.final());
}
