//! xz example CLI: `xz encode [FILE|-] > out`, `xz decode [FILE|-] > out`,
//! sharing the scaffolding in `examples/cli.zig`.
//!
//! `encode` runs the input through `xz.Writer.streamAll` at the default
//! options (level 1, CRC-64), writing one Stream. The writer buffer is about
//! 6.2 MiB, so it comes from the arena rather than the stack; nothing else
//! is allocated.
//!
//! `decode` runs the input through `xz.Reader.streamAll`, which decodes
//! every Stream and Stream Padding in the file and writes the concatenation.
//! The reader buffer is about 8.2 MiB, so it comes from the arena rather than
//! the stack; nothing else is allocated.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const cli = @import("cli");
const xz = @import("compress").xz;

/// The codec's CLI surface: `main` runs it, the tests drive the same pump.
const codec: cli.Codec = .{
    .name = "xz",
    .encode = encode,
    .decode = decode,
};

fn encode(arena: Allocator, in: *Io.Reader, out: *Io.Writer) !void {
    // The default options are level 1 (a 1 MiB dictionary) and CRC-64; the
    // level's dictionary sizes the writer buffer (about 6.2 MiB).
    const dict_len = 1024 * 1024;
    const buffer = try arena.create(xz.Writer.Buffer(dict_len));
    defer arena.destroy(buffer);
    _ = try xz.Writer.streamAll(dict_len, in, out, buffer, .{});
}

fn decode(arena: Allocator, in: *Io.Reader, out: *Io.Writer) !void {
    // The default buffer is about 8.2 MiB: never a stack local.
    const buffer = try arena.create(xz.Reader.DefaultBuffer);
    defer arena.destroy(buffer);
    _ = try xz.Reader.streamAll(xz.Reader.default_dict_len, in, out, buffer);
}

pub fn main(init: std.process.Init) !u8 {
    return cli.run(codec, init);
}

test "example: encode and decode round-trip" {
    try cli.expectRoundTrip(codec, "hello hello hello, streaming xz round-trip");
    // A staged shape crosses the 64 KiB LZMA2 chunk boundary.
    const big = try std.testing.allocator.alloc(u8, 70_000);
    defer std.testing.allocator.free(big);
    for (big, 0..) |*byte, i| byte.* = @truncate((i *% 37) ^ (i >> 3));
    try cli.expectRoundTrip(codec, big);
}

test "example: the empty stream decodes to nothing" {
    // The 32-byte zero-Block Stream with a CRC32 Check (xz-file-format.txt
    // §2.1): Header, empty Index, Footer.
    const empty = [_]u8{
        0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x00, 0x00, 0x01, 0x69, 0x22, 0xde, 0x36,
        0x00, 0x00, 0x00, 0x00, 0x1c, 0xdf, 0x44, 0x21, 0x90, 0x42, 0x99, 0x0d,
        0x01, 0x00, 0x00, 0x00, 0x00, 0x01, 0x59, 0x5a,
    };
    var plain: Io.Writer.Allocating = .init(testing.allocator);
    defer plain.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Io.Reader = .fixed(&empty);
    try decode(arena.allocator(), &in, &plain.writer);
    try testing.expectEqual(@as(usize, 0), plain.written().len);
    try testing.expectEqual(@as(usize, empty.len), in.seek);
}

test "example: the hello stream decodes" {
    // The crc64 "Hello\nWorld!\n" Stream (one uncompressed LZMA2 chunk,
    // 72 bytes; the Check value is pinned in src/xz/check.zig).
    const hello = [_]u8{
        0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x00, 0x00, 0x04, 0xe6, 0xd6, 0xb4, 0x46,
        0x02, 0x00, 0x21, 0x01, 0x16, 0x00, 0x00, 0x00, 0x74, 0x2f, 0xe5, 0xa3,
        0x01, 0x00, 0x0c, 0x48, 0x65, 0x6c, 0x6c, 0x6f, 0x0a, 0x57, 0x6f, 0x72,
        0x6c, 0x64, 0x21, 0x0a, 0x00, 0x00, 0x00, 0x00, 0xef, 0x2e, 0x88, 0x11,
        0x9d, 0x3f, 0x96, 0xca, 0x00, 0x01, 0x25, 0x0d, 0x71, 0x19, 0xc4, 0xb6,
        0x1f, 0xb6, 0xf3, 0x7d, 0x01, 0x00, 0x00, 0x00, 0x00, 0x04, 0x59, 0x5a,
    };
    var plain: Io.Writer.Allocating = .init(testing.allocator);
    defer plain.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Io.Reader = .fixed(&hello);
    try decode(arena.allocator(), &in, &plain.writer);
    try testing.expectEqualStrings("Hello\nWorld!\n", plain.written());
    try testing.expectEqual(@as(usize, hello.len), in.seek);
}

test "example: concatenated streams decode to the concatenation" {
    // The walk decodes every Stream in the file; two hello Streams give 26
    // bytes. The crc32 stream is built byte for byte the same way.
    const hello_crc64 = [_]u8{
        0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x00, 0x00, 0x04, 0xe6, 0xd6, 0xb4, 0x46,
        0x02, 0x00, 0x21, 0x01, 0x16, 0x00, 0x00, 0x00, 0x74, 0x2f, 0xe5, 0xa3,
        0x01, 0x00, 0x0c, 0x48, 0x65, 0x6c, 0x6c, 0x6f, 0x0a, 0x57, 0x6f, 0x72,
        0x6c, 0x64, 0x21, 0x0a, 0x00, 0x00, 0x00, 0x00, 0xef, 0x2e, 0x88, 0x11,
        0x9d, 0x3f, 0x96, 0xca, 0x00, 0x01, 0x25, 0x0d, 0x71, 0x19, 0xc4, 0xb6,
        0x1f, 0xb6, 0xf3, 0x7d, 0x01, 0x00, 0x00, 0x00, 0x00, 0x04, 0x59, 0x5a,
    };
    var pair: [hello_crc64.len * 2]u8 = undefined;
    for (pair[0..hello_crc64.len], hello_crc64) |*d, s| d.* = s;
    for (pair[hello_crc64.len..], hello_crc64) |*d, s| d.* = s;
    var plain: Io.Writer.Allocating = .init(testing.allocator);
    defer plain.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Io.Reader = .fixed(&pair);
    try decode(arena.allocator(), &in, &plain.writer);
    try testing.expectEqualStrings(
        "Hello\nWorld!\nHello\nWorld!\n",
        plain.written(),
    );
    try testing.expectEqual(@as(usize, pair.len), in.seek);
}

test "example: a tail that cannot begin a stream fails" {
    var framed: [36]u8 = undefined;
    const empty = [_]u8{
        0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x00, 0x00, 0x01, 0x69, 0x22, 0xde, 0x36,
        0x00, 0x00, 0x00, 0x00, 0x1c, 0xdf, 0x44, 0x21, 0x90, 0x42, 0x99, 0x0d,
        0x01, 0x00, 0x00, 0x00, 0x00, 0x01, 0x59, 0x5a,
    };
    for (framed[0..empty.len], empty) |*d, s| d.* = s;
    framed[empty.len..].* = "junk".*;
    var plain: Io.Writer.Allocating = .init(testing.allocator);
    defer plain.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Io.Reader = .fixed(&framed);
    try testing.expectError(error.ReadFailed, decode(arena.allocator(), &in, &plain.writer));
}
