//! xz.encode: the one-shot `.xz` encoder, its level/check options, the
//! output bound, and the caller-owned workspace.
//!
//! One call writes one complete Stream: the Stream Header, zero Blocks for
//! empty input (the 32-byte zero-Block Stream matching the xz CLI and
//! Python) or one Block with the minimal 12-byte Block Header (no optional
//! size fields), LZMA2 chunks of at most 64 KiB uncompressed (uncompressed
//! fallback for a chunk that does not shrink), Block Padding, the selected
//! Check (CRC-64 by default), the single-record Index, and the Stream
//! Footer. The levels are the xz CLI's fast-mode family (`-0`..`-3`): a
//! hash chain with lazy parsing and `lc = 3, lp = 0, pb = 2`; the contract
//! is a class pin, not byte parity with liblzma.
//!
//! Nothing is allocated on the codec path. Level `@"0"`'s workspace (about
//! 1.7 MiB) fits `compress`'s stack form; levels `@"1"`..`@"3"` exceed the
//! package's ~2 MiB stack budget and return `error.BufferRequired` from
//! `compress`, and `compressBuffered` serves every level over a caller-owned
//! `Buffer(dict_len)`.
//!
//! Format: docs/specs/xz-file-format.txt and
//! docs/specs/lzma-specification.txt; the LZMA2 chunk wire rules follow
//! liblzma 5.8.4 (`lzma2_encoder.c`), as the decoder does.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const DefaultPrng = std.Random.DefaultPrng;
const testing = std.testing;

const internal = @import("../internal/root.zig");
const sentinel = internal.sentinel;
const repeat = @import("../repeat.zig");
const check = @import("check.zig");
const decode = @import("decode.zig");
const golden = @import("golden.zig");
const lzma2_encode = @import("lzma2_encode.zig");
const stream_encode = @import("stream_encode.zig");

/// The compression levels this encoder implements, named by the xz CLI's
/// fast-mode preset numbers. The tag is the level number. Levels 4-9 are
/// the BT4/optimal-parser family and are not representable; `fromInt`
/// returns null for them.
pub const Level = enum(u8) {
    /// The `xz -0` class: 256 KiB dictionary, `nice_len` 128, depth 4.
    @"0" = 0,
    /// The `xz -1` class: 1 MiB dictionary, `nice_len` 128, depth 8.
    @"1" = 1,
    /// The `xz -2` class: 2 MiB dictionary, `nice_len` 273, depth 24.
    @"2" = 2,
    /// The `xz -3` class: 4 MiB dictionary, `nice_len` 273, depth 48.
    @"3" = 3,

    /// The level for a CLI-scale number, or `null` when this encoder does
    /// not implement it. Use this at a boundary where the number comes from
    /// outside the type system; a literal needs no conversion.
    pub fn fromInt(number: u8) ?Level {
        return std.enums.fromInt(Level, number);
    }

    /// The level's LZMA2 dictionary size in bytes: the largest match
    /// distance the stream declares and uses.
    pub fn dictionarySize(self: Level) usize {
        return switch (self) {
            .@"0" => 256 * 1024,
            .@"1" => 1024 * 1024,
            .@"2" => 2 * 1024 * 1024,
            .@"3" => 4 * 1024 * 1024,
        };
    }
};

/// The Block Check kinds the encoder can emit, named by their xz Check IDs
/// (`xz-file-format.txt §2.1.1.2`).
pub const Check = enum(u4) {
    none = 0,
    crc32 = 1,
    crc64 = 4,
    sha256 = 0xa,
};

/// `compress`'s options.
// ast-grep-ignore: public-struct-field-default -- options bag: call sites override one knob
pub const Options = struct {
    /// The compression level. Defaults to the `xz -1` class.
    level: Level = .@"1",
    /// The Block Check. Defaults to CRC-64, matching the xz CLI and Python.
    check: Check = .crc64,
};

/// The caller-owned encoder workspace, sized for a dictionary capacity of
/// `dict_len` bytes (`dict_len >= 4096`); `Writer.Buffer(dict_len)` is the
/// same type. Its fields are the window (`dict_len + 64 KiB`), the chain
/// links (`dict_len` `u32`s), the hash head table, the 64 KiB chunk-output
/// region, and the LZMA probability tables.
pub const Buffer = stream_encode.Buffer;

fn checkKind(kind: Check) check.Kind {
    return switch (kind) {
        .none => .none,
        .crc32 => .crc32,
        .crc64 => .crc64,
        .sha256 => .sha256,
    };
}

/// The conservative bound on a complete Stream for an `input_len`-byte
/// source: 32 for empty input; otherwise `input_len + 5 * ceil(input_len /
/// 65536) + 128`. The 5 bytes per 64 KiB chunk cover the largest chunk
/// header (an LZMA chunk with properties, whose payload is at most
/// `uncompressed - 1`); the 128 covers the Stream and Block Headers, up to
/// three Block Padding bytes, the largest Check (32), the one-record Index
/// (at most 24 bytes), and the Footer (12).
pub fn maxCompressedLength(input_len: usize) usize {
    if (input_len == 0) return 32;
    var chunks = input_len / lzma2_encode.max_chunk;
    if (input_len % lzma2_encode.max_chunk != 0) chunks += 1;
    return input_len +| (5 *| chunks) +| 128;
}

/// Compress `source` into `target` as one complete `.xz` Stream and return
/// the Stream length. `target` should be at least
/// `maxCompressedLength(source.len)`; the encoder writes only inside it and
/// returns `error.BufferTooSmall` before writing past `target.len` (its
/// contents are unspecified after an error). Nothing is allocated.
///
/// The stack form carries level `@"0"`'s `Buffer(256 KiB)` (about 1.7 MiB);
/// levels `@"1"`..`@"3"` return `error.BufferRequired` without touching
/// `target` — use `compressBuffered`, or `Writer` for streaming. The output
/// is deterministic: the same source and options produce the same bytes.
pub fn compress(
    source: []const u8,
    target: []u8,
    options: Options,
) error{ BufferTooSmall, BufferRequired }!usize {
    return switch (options.level) {
        .@"0" => compressLevel0(source, target, options),
        .@"1", .@"2", .@"3" => error.BufferRequired,
    };
}

/// One level's stack-form Stream: the `Buffer(256 KiB)` local and the
/// shared encoder body. Kept out of line so `compress`'s own frame stays
/// small.
noinline fn compressLevel0(
    source: []const u8,
    target: []u8,
    options: Options,
) error{ BufferTooSmall, BufferRequired }!usize {
    const dict_len = 256 * 1024;
    comptime assert(Level.@"0".dictionarySize() == dict_len);
    var buffer: Buffer(dict_len) = .{};
    return compressBuffered(dict_len, source, target, &buffer, options);
}

/// `compress` over a caller-owned `Buffer(dict_len)`: the same Stream, for
/// any runtime `options.level` whose dictionary is at most `dict_len` (a
/// documented precondition, asserted in debug builds; the level, not the
/// buffer capacity, fixes the stream's dictionary and match distance). The
/// buffer's contents are unspecified after the call. Nothing is allocated.
pub fn compressBuffered(
    comptime dict_len: usize,
    source: []const u8,
    target: []u8,
    buffer: *Buffer(dict_len),
    options: Options,
) error{BufferTooSmall}!usize {
    assert(options.level.dictionarySize() <= dict_len);
    return compressInto(dict_len, source, target, buffer, options) catch |err| switch (err) {
        error.WriteFailed => error.BufferTooSmall,
    };
}

/// The shared one-shot body: the fixed writer over `target` maps a full
/// target to `error.BufferTooSmall`, and the source itself is the match
/// finder's window (base 0) for every chunk.
fn compressInto(
    comptime dict_len: usize,
    source: []const u8,
    target: []u8,
    buffer: *Buffer(dict_len),
    options: Options,
) Io.Writer.Error!usize {
    var out: Io.Writer = .fixed(target);
    var stream: stream_encode.StreamWriter = .init(
        dict_len,
        &out,
        buffer,
        stream_encode.paramsForLevel(@backingInt(options.level)),
        checkKind(options.check),
    );
    if (source.len == 0) {
        try stream.finish();
        return out.end;
    }
    var pos: usize = 0;
    while (pos < source.len) {
        const take = @min(lzma2_encode.max_chunk, source.len - pos);
        const chunk = source[pos..][0..take];
        // The one-shot source is the window itself: the finder reads the
        // history and the chunk directly at absolute positions (base 0),
        // with the slice ending at this chunk's end so a match cannot cross
        // the LZMA2 chunk boundary.
        const window = source[0 .. pos + take];
        try stream.writeChunk(chunk, window, 0);
        pos += take;
    }
    try stream.finish();
    return out.end;
}

// ---------------------------------------------------------------------------
// Tests. Spec: xz-file-format.txt §1.2, §2.1, §2.1.1, §2.1.2, §3.1, §3.3,
// §3.4, §4, §5.3.1; lzma-specification.txt "The new scheme to encode LZMA
// properties". Every encode is decoded through our decoder with the
// sentinel overrun check; the empty Streams are compared to the golden
// xz-CLI/Python bytes; the output pins are our own encoder's bytes.
// ---------------------------------------------------------------------------

const Fill = enum { random, text, runs };

fn fillShape(dest: []u8, kind: Fill, seed: u32) void {
    const text =
        "Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor " ++
        "incididunt ut labore et dolore magna aliqua. Ut enim ad minim veniam, quis nostrud " ++
        "exercitation ullamco laboris nisi ut aliquip ex ea commodo consequat.\n";
    switch (kind) {
        .random => {
            var prng: DefaultPrng = .init(seed);
            const rng = prng.random();
            for (dest) |*byte| byte.* = @truncate(rng.int(u32) >> 24);
        },
        .text => {
            for (dest, 0..) |*byte, i| byte.* = text[i % text.len];
        },
        .runs => {
            for (dest, 0..) |*byte, i| byte.* = "abcabcabc "[i % 10];
        },
    }
}

/// Compress `source` with `compressBuffered`, check the bound, determinism,
/// the untouched bytes past the output, and that our decoder decodes it
/// byte-exact with its sentinel intact.
fn checkEncode(
    comptime dict_len: usize,
    buffer: *Buffer(dict_len),
    source: []const u8,
    options: Options,
) !void {
    const gpa = testing.allocator;
    const cap = maxCompressedLength(source.len);
    try testing.expect(cap >= 32);
    const storage = try gpa.alloc(u8, cap + sentinel.len);
    defer gpa.free(storage);
    const again = try gpa.alloc(u8, cap + sentinel.len);
    defer gpa.free(again);
    sentinel.fill(storage);
    sentinel.fill(again);
    const n = try compressBuffered(dict_len, source, storage[0..cap], buffer, options);
    try testing.expect(n <= cap);
    try sentinel.expect(storage, n);
    const n2 = try compressBuffered(dict_len, source, again[0..cap], buffer, options);
    try testing.expectEqual(n, n2);
    try testing.expectEqualSlices(u8, storage[0..n], again[0..n]);

    const plain = try gpa.alloc(u8, source.len + sentinel.len);
    defer gpa.free(plain);
    sentinel.fill(plain);
    const decoded = try decode.decompress(storage[0..n], plain[0..source.len]);
    try testing.expectEqual(source.len, decoded);
    try testing.expectEqualSlices(u8, source, plain[0..decoded]);
    try sentinel.expect(plain, decoded);
}

test "encode: the level table, Check IDs, and buffer sizes" {
    // Level.fromInt maps 0..3 and rejects the BT/optimal-parser family.
    try testing.expectEqual(Level.@"0", Level.fromInt(0).?);
    try testing.expectEqual(Level.@"1", Level.fromInt(1).?);
    try testing.expectEqual(Level.@"2", Level.fromInt(2).?);
    try testing.expectEqual(Level.@"3", Level.fromInt(3).?);
    for ([_]u8{ 4, 5, 6, 7, 8, 9, 10, 100, 255 }) |n| {
        try testing.expectEqual(@as(?Level, null), Level.fromInt(n));
    }
    // The dictionary sizes and the emitted property codes (xz presets).
    const expected = [_]struct { dict: usize, code: u8 }{
        .{ .dict = 256 * 1024, .code = 12 },
        .{ .dict = 1024 * 1024, .code = 16 },
        .{ .dict = 2 * 1024 * 1024, .code = 18 },
        .{ .dict = 4 * 1024 * 1024, .code = 20 },
    };
    const levels = [_]Level{ .@"0", .@"1", .@"2", .@"3" };
    for (levels, expected, 0..) |level, row, i| {
        try testing.expectEqual(row.dict, level.dictionarySize());
        const params = stream_encode.paramsForLevel(@intCast(i));
        try testing.expectEqual(row.dict, params.dict_size);
        try testing.expectEqual(row.code, params.dict_code);
    }
    // The Check IDs are the low-nibble Stream Flags values.
    try testing.expectEqual(@as(u8, 0x00), check.Kind.none.id());
    try testing.expectEqual(@as(u8, 0x01), check.Kind.crc32.id());
    try testing.expectEqual(@as(u8, 0x04), check.Kind.crc64.id());
    try testing.expectEqual(@as(u8, 0x0a), check.Kind.sha256.id());
    try testing.expectEqual(@as(u4, 0), @backingInt(Check.none));
    try testing.expectEqual(@as(u4, 1), @backingInt(Check.crc32));
    try testing.expectEqual(@as(u4, 4), @backingInt(Check.crc64));
    try testing.expectEqual(@as(u4, 0xa), @backingInt(Check.sha256));
    // The workspace sizes, rounded to the struct alignment.
    try testing.expectEqual(@as(usize, 183_920), @sizeOf(Buffer(4096)));
    try testing.expectEqual(@as(usize, 1_732_208), @sizeOf(Buffer(256 * 1024)));
    try testing.expectEqual(@as(usize, 6_450_800), @sizeOf(Buffer(1024 * 1024)));
    try testing.expectEqual(@as(usize, 12_742_256), @sizeOf(Buffer(2 * 1024 * 1024)));
    try testing.expectEqual(@as(usize, 25_325_168), @sizeOf(Buffer(4 * 1024 * 1024)));
    try testing.expect(@sizeOf(Buffer(256 * 1024)) < 2 * 1024 * 1024);
}

test "encode: maxCompressedLength covers the empty and populated bounds" {
    try testing.expectEqual(@as(usize, 32), maxCompressedLength(0));
    try testing.expectEqual(@as(usize, 1 + 5 + 128), maxCompressedLength(1));
    try testing.expectEqual(@as(usize, 65536 + 5 + 128), maxCompressedLength(65536));
    try testing.expectEqual(@as(usize, 65537 + 10 + 128), maxCompressedLength(65537));
    try testing.expect(maxCompressedLength(65537) > maxCompressedLength(65536));
    try testing.expect(maxCompressedLength(1_000_000) >= 1_000_000);
}

test "encode: empty input is the golden 32-byte zero-Block Stream" {
    // §2.1 — the empty Stream matches the xz CLI's and Python's bytes for
    // every Check; the stack form (level 0) emits it directly.
    const checks = [_]Check{ .none, .crc32, .crc64, .sha256 };
    for (checks, golden.empty_streams) |kind, golden_case| {
        var storage: [32 + @as(usize, sentinel.len)]u8 = undefined;
        sentinel.fill(&storage);
        const n = try compress("", storage[0..32], .{ .level = .@"0", .check = kind });
        try testing.expectEqual(@as(usize, 32), n);
        try testing.expectEqualSlices(u8, golden_case.source, storage[0..n]);
        try sentinel.expect(&storage, n);
    }
    // The default options on compressBuffered (level 1, crc64) match too.
    const gpa = testing.allocator;
    const buffer = try gpa.create(Buffer(1024 * 1024));
    defer gpa.destroy(buffer);
    var storage: [32 + @as(usize, sentinel.len)]u8 = undefined;
    sentinel.fill(&storage);
    const n = try compressBuffered(1024 * 1024, "", storage[0..32], buffer, .{});
    try testing.expectEqual(@as(usize, 32), n);
    try testing.expectEqualSlices(u8, golden.empty_streams[2].source, storage[0..n]);
    try sentinel.expect(&storage, n);
}

test "encode: hello round-trips at every Check and every level" {
    // The 13-byte Hello stream at all four Checks (level 1's class) and all
    // four levels (crc64), over a single 4 MiB-capacity buffer.
    const gpa = testing.allocator;
    const buffer = try gpa.create(Buffer(4 * 1024 * 1024));
    defer gpa.destroy(buffer);
    const checks = [_]Check{ .none, .crc32, .crc64, .sha256 };
    for (checks) |kind| {
        try checkEncode(4 * 1024 * 1024, buffer, golden.hello_plain, .{
            .level = .@"1",
            .check = kind,
        });
    }
    const levels = [_]Level{ .@"0", .@"1", .@"2", .@"3" };
    for (levels) |level| {
        try checkEncode(4 * 1024 * 1024, buffer, golden.hello_plain, .{
            .level = level,
            .check = .crc64,
        });
    }
}

test "encode: the size ladder round-trips inside maxCompressedLength" {
    // Boundaries around the 64 KiB LZMA2 chunk cap and small sizes, over
    // text, a repetitive pattern, and incompressible random bytes (the
    // uncompressed-chunk fallback path). Level 0's 256 KiB workspace.
    const gpa = testing.allocator;
    const buffer = try gpa.create(Buffer(256 * 1024));
    defer gpa.destroy(buffer);
    const sizes = [_]usize{
        0,   1,   2,    3,     63,    64,    65,      127,
        128, 129, 4096, 65535, 65536, 65537, 131_072, 200_000,
    };
    const source = try gpa.alloc(u8, 200_000);
    defer gpa.free(source);
    const kinds = [_]Fill{ .text, .runs, .random };
    for (kinds) |kind| {
        for (sizes) |size| {
            fillShape(source[0..size], kind, @intCast(size ^ 0x51ed));
            if (kind == .random and size > 65_537) continue;
            try checkEncode(256 * 1024, buffer, source[0..size], .{
                .level = .@"0",
                .check = .crc64,
            });
        }
    }
    // The Check matrix on one compressible and one incompressible shape
    // (the Check field's size drives Block Padding).
    for ([_]Check{ .none, .crc32, .crc64, .sha256 }) |kind| {
        fillShape(source[0..65], .text, 7);
        try checkEncode(256 * 1024, buffer, source[0..65], .{ .level = .@"0", .check = kind });
        fillShape(source[0..65], .random, 9);
        try checkEncode(256 * 1024, buffer, source[0..65], .{ .level = .@"0", .check = kind });
    }
}

test "encode: compress level 0 works on the stack and levels 1-3 return BufferRequired" {
    // Level 0's 1.7 MiB workspace rides compress's stack frame.
    var storage: [256 + @as(usize, sentinel.len)]u8 = undefined;
    sentinel.fill(&storage);
    const plain = repeat.repeatString("the quick brown fox jumps over the lazy dog. ", 3);
    const n = try compress(plain, storage[0..256], .{ .level = .@"0" });
    try testing.expect(n > 0);
    try testing.expect(n <= 256);
    try sentinel.expect(&storage, n);
    var decoded: [plain.len + @as(usize, sentinel.len)]u8 = undefined;
    sentinel.fill(&decoded);
    const got = try decode.decompress(storage[0..n], decoded[0..plain.len]);
    try testing.expectEqualStrings(plain, decoded[0..got]);
    try sentinel.expect(&decoded, got);

    // Levels 1..3 refuse the stack form before touching the target.
    for ([_]Level{ .@"1", .@"2", .@"3" }) |level| {
        var untouched: [64 + @as(usize, sentinel.len)]u8 = undefined;
        sentinel.fill(&untouched);
        try testing.expectError(
            error.BufferRequired,
            compress(plain, untouched[0..64], .{ .level = level }),
        );
        try sentinel.expect(&untouched, 0);
    }
}

test "encode: BufferTooSmall never writes past the target cap" {
    const gpa = testing.allocator;
    const buffer = try gpa.create(Buffer(256 * 1024));
    defer gpa.destroy(buffer);
    const source = repeat.repeatString("the quick brown fox jumps over the lazy dog. ", 20);
    const cap = maxCompressedLength(source.len);
    const full = try gpa.alloc(u8, cap);
    defer gpa.free(full);
    const n = try compressBuffered(256 * 1024, source, full, buffer, .{ .level = .@"0" });
    try testing.expect(n > 0);
    // One byte short: BufferTooSmall, and the bytes from the cap on stay
    // untouched.
    const storage = try gpa.alloc(u8, (n - 1) + sentinel.len);
    defer gpa.free(storage);
    sentinel.fill(storage);
    try testing.expectError(
        error.BufferTooSmall,
        compressBuffered(256 * 1024, source, storage[0 .. n - 1], buffer, .{ .level = .@"0" }),
    );
    try sentinel.expect(storage, n - 1);
}

test "encode: the golden own-output pins match the encoder" {
    // golden.encoder_pins are our encoder's own bytes at the default options
    // (level @"1", CRC-64); they pin the raw-fallback and LZMA-chunk paths
    // and the container fields without claiming liblzma byte parity.
    const gpa = testing.allocator;
    const buffer = try gpa.create(Buffer(1024 * 1024));
    defer gpa.destroy(buffer);
    for (golden.encoder_pins) |pin| {
        const target = try gpa.alloc(u8, maxCompressedLength(pin.plain.len));
        defer gpa.free(target);
        const n = try compressBuffered(1024 * 1024, pin.plain, target, buffer, .{});
        try testing.expectEqual(pin.source.len, n);
        try testing.expectEqualSlices(u8, pin.source, target[0..n]);
        var decoded: [128 + @as(usize, sentinel.len)]u8 = undefined;
        sentinel.fill(&decoded);
        const got = try decode.decompress(pin.source, decoded[0..pin.plain.len]);
        try testing.expectEqual(pin.plain.len, got);
        try testing.expectEqualSlices(u8, pin.plain, decoded[0..got]);
        try sentinel.expect(&decoded, got);
    }
}
