//! bzip2 example CLI: `bzip2 decode [FILE|-] > out`. Shared scaffolding in
//! `examples/cli.zig`; decode-only until the encoder slice lands.
//!
//! `decode` runs the input through `bzip2.Reader.streamAll`, which decodes
//! every stream in the input and writes the concatenation. Each stream is
//! consumed exactly through its last byte, so the walk starts the next one
//! at the right position; a tail that cannot begin a stream is an error. The
//! reader's buffer is 3.6 MiB, so it comes from the arena rather than the
//! stack; nothing else is allocated.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const cli = @import("cli");
const bzip2 = @import("compress").bzip2;

/// Decode every bzip2 stream in `in` into `out` (the concatenation).
fn decode(arena: Allocator, in: *Io.Reader, out: *Io.Writer) !void {
    // The reader's buffer is 3,637,440 bytes: never a stack local.
    const buffer = try arena.create(bzip2.Reader.Buffer);
    _ = try bzip2.Reader.streamAll(in, out, buffer);
}

/// The codec's CLI surface: `main` runs it, the tests drive the same pump.
const codec: cli.Codec = .{
    .name = "bzip2",
    .encode = null,
    .decode = decode,
};

pub fn main(init: std.process.Init) !u8 {
    return cli.run(codec, init);
}

/// MSB-first hex decoding at comptime for the test streams.
fn hex(comptime text: []const u8) [text.len / 2]u8 {
    @setEvalBranchQuota(100_000);
    comptime std.debug.assert(text.len % 2 == 0);
    var bytes: [text.len / 2]u8 = undefined;
    for (&bytes, 0..) |*byte, i| {
        byte.* = std.fmt.parseInt(u8, text[i * 2 ..][0..2], 16) catch unreachable;
    }
    return bytes;
}

/// Go compress/bzip2 TestReader's "hello world" stream (48 bytes):
/// "hello world\n".
const hello_stream = hex(
    "425a68393141592653594eece83600000251800010400006449080200031064c" ++
        "4101a7a9a580bb9431f8bb9229c28482776741b0",
);

test "example: the published stream decodes through the pump" {
    var plain: Io.Writer.Allocating = .init(testing.allocator);
    defer plain.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Io.Reader = .fixed(&hello_stream);
    try decode(arena.allocator(), &in, &plain.writer);
    try testing.expectEqualStrings("hello world\n", plain.written());
}

test "example: the empty stream decodes to nothing" {
    // T5 — the 14-byte empty stream: BZh9, end marker, combined CRC 0.
    const empty = [_]u8{
        'B', 'Z', 'h', '9', 0x17, 0x72, 0x45, 0x38, 0x50, 0x90, 0, 0, 0, 0,
    };
    var plain: Io.Writer.Allocating = .init(testing.allocator);
    defer plain.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Io.Reader = .fixed(&empty);
    try decode(arena.allocator(), &in, &plain.writer);
    try testing.expectEqual(@as(usize, 0), plain.written().len);
    try testing.expectEqual(@as(usize, 14), in.seek);
}

test "example: the walk decodes concatenated streams" {
    const framed = hello_stream ++ hello_stream;
    var plain: Io.Writer.Allocating = .init(testing.allocator);
    defer plain.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Io.Reader = .fixed(&framed);
    try decode(arena.allocator(), &in, &plain.writer);
    try testing.expectEqualStrings("hello world\nhello world\n", plain.written());
}

test "example: a tail that cannot begin a stream fails" {
    const framed = hello_stream ++ [_]u8{ 'X', 'Y', 'Z' };
    var plain: Io.Writer.Allocating = .init(testing.allocator);
    defer plain.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Io.Reader = .fixed(&framed);
    try testing.expectError(error.ReadFailed, decode(arena.allocator(), &in, &plain.writer));
}
