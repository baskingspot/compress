//! LZ4 example CLI: `lz4 encode [FILE|-] > out`,
//! `lz4 decode [FILE|-] > out`. Shared scaffolding in `examples/cli.zig`.
//!
//! `encode` runs the input through `lz4.Writer.streamAll`, which writes one
//! LZ4 frame (RFC-style frame header without a content size, blocks split at
//! 64 KB, EndMark, content checksum). `decode` runs the input through
//! `lz4.Reader.streamAll`, which decodes every standard frame and skips every
//! skippable frame to the input's end; an empty input is a clean zero-byte
//! decode. Bytes where a frame should start must be a valid frame magic or the
//! decode fails (`BadMagic` in the reader, surfaced as `error.ReadFailed`).
//!
//! The writer and reader buffers are about 8.3 MiB and 8.1 MiB, too large for a
//! stack local under the usual 8 MiB stack limit, so the pumps allocate them
//! from the run's arena for the call. The codec itself does not allocate; the
//! allocator is this example's.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const cli = @import("cli");
const lz4 = @import("compress").lz4;

/// The codec's CLI surface: `main` runs it, the tests drive the same pumps.
const codec: cli.Codec = .{
    .name = "lz4",
    .encode = encode,
    .decode = decode,
};

pub fn main(init: std.process.Init) !u8 {
    return cli.run(codec, init);
}

fn encode(arena: Allocator, in: *Io.Reader, out: *Io.Writer) !void {
    const buffer = try arena.create(lz4.Writer.Buffer);
    _ = try lz4.Writer.streamAll(in, out, buffer, .{});
}

fn decode(arena: Allocator, in: *Io.Reader, out: *Io.Writer) !void {
    const buffer = try arena.create(lz4.Reader.Buffer);
    _ = try lz4.Reader.streamAll(in, out, buffer);
}

/// Run `text` through both pumps with a real arena for the MiB-scale
/// buffers (the pumps take an arena they may allocate from).
fn expectRoundTrip(text: []const u8) !void {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var compressed: Io.Writer.Allocating = .init(testing.allocator);
    defer compressed.deinit();
    var in: Io.Reader = .fixed(text);
    try encode(arena, &in, &compressed.writer);
    var plain: Io.Writer.Allocating = .init(testing.allocator);
    defer plain.deinit();
    var z: Io.Reader = .fixed(compressed.written());
    try decode(arena, &z, &plain.writer);
    try testing.expectEqualStrings(text, plain.written());
}

test "example: streaming round-trip" {
    try expectRoundTrip("hello hello hello, streaming lz4 round-trip");
}

test "example: a multi-block input round-trips" {
    const input = try std.testing.allocator.alloc(u8, 200_000);
    defer std.testing.allocator.free(input);
    for (input, 0..) |*byte, i| byte.* = @truncate(i *% 31 +% i / 97);
    try expectRoundTrip(input);
}

test "example: empty input and concatenated frames round-trip" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var frames: Io.Writer.Allocating = .init(testing.allocator);
    defer frames.deinit();
    var first: Io.Reader = .fixed("first");
    try encode(arena, &first, &frames.writer);
    var second: Io.Reader = .fixed("second");
    try encode(arena, &second, &frames.writer);

    var plain: Io.Writer.Allocating = .init(testing.allocator);
    defer plain.deinit();
    var in: Io.Reader = .fixed(frames.written());
    try decode(arena, &in, &plain.writer);
    try testing.expectEqualStrings("firstsecond", plain.written());
    try testing.expectEqual(frames.written().len, in.seek);

    var empty_plain: Io.Writer.Allocating = .init(testing.allocator);
    defer empty_plain.deinit();
    var empty_in: Io.Reader = .fixed("");
    try decode(arena, &empty_in, &empty_plain.writer);
    try testing.expectEqual(@as(usize, 0), empty_plain.written().len);
}
