//! Fuzz targets for the LZ4 block codec:
//!
//!   - `fuzzBlockDecode`: arbitrary bytes into `decompressBlock`, with a
//!     sentinel overrun check and an encode/decode round trip after success.
//!   - `fuzzBlockRoundTrip`: structured shapes through both directions, with
//!     the compressed-size bound and exact decoded output checked.
//!
//! Run with `just fuzz <budget>` in safe mode. Per-iteration caps keep a
//! corrupt length from turning into unbounded work. The codec allocates
//! nothing.
//!
//! Spec: docs/specs/lz4-block-format.md, "Compressed block format" and "Safe
//! decoding".

const std = @import("std");
const assert = std.debug.assert;
const math = std.math;
const testing = std.testing;
const Smith = testing.Smith;

const fastmem = @import("fastmem");

const internal = @import("../internal/root.zig");
const State = internal.reader.State;
const sentinel = internal.sentinel;
const common = @import("common.zig");
const decode = @import("decode.zig");
const encode = @import("encode.zig");
const frame = @import("frame.zig");
const golden = @import("golden.zig");
const Reader = @import("Reader.zig");

const source_max: usize = 8 * 1024;
const block_max: usize = 128 * 1024;
const guard_len: usize = 256;

fn rangeAtMost(smith: *Smith, at_least: usize, at_most: usize) usize {
    assert(at_least <= at_most);
    assert(at_most <= math.maxInt(u32));
    return smith.valueRangeAtMost(u32, @intCast(at_least), @intCast(at_most));
}

fn blockRoundTrip(bytes: []const u8) !void {
    assert(bytes.len <= block_max);
    var compressed: [encode.maxCompressedBlockLength(block_max)]u8 = undefined;
    const compressed_len = try encode.compressBlock(bytes, &compressed);
    try testing.expect(compressed_len <= encode.maxCompressedBlockLength(bytes.len));
    try golden.expectEncoderBlock(bytes, compressed[0..compressed_len]);

    var window: [block_max + guard_len]u8 = undefined;
    sentinel.fill(window[0 .. bytes.len + guard_len]);
    const decoded_len = try decode.decompressBlock(
        compressed[0..compressed_len],
        window[0..bytes.len],
    );
    try testing.expectEqual(bytes.len, decoded_len);
    try testing.expectEqualSlices(u8, bytes, window[0..decoded_len]);
    try sentinel.expect(window[0 .. bytes.len + guard_len], bytes.len);
}

/// Arbitrary block decode. Every outcome is either `DecompressionFailed` or
/// exactly `target.len` bytes that survive a re-encode round trip. The sentinel
/// region is checked after both outcomes.
fn fuzzBlockDecode(_: void, smith: *Smith) anyerror!void {
    var source_buf: [source_max]u8 = undefined;
    const source = source_buf[0..smith.slice(&source_buf)];
    const target_len = rangeAtMost(smith, 0, block_max);

    var window: [block_max + guard_len]u8 = undefined;
    sentinel.fill(window[0 .. target_len + guard_len]);
    const target = window[0..target_len];
    if (decode.decompressBlock(source, target)) |decoded_len| {
        try testing.expectEqual(target_len, decoded_len);
        try blockRoundTrip(target);
    } else |err| {
        try testing.expectEqual(error.DecompressionFailed, err);
    }
    try sentinel.expect(window[0 .. target_len + guard_len], target_len);
}

test "lz4 fuzz: block decode" {
    try testing.fuzz({}, fuzzBlockDecode, .{});
}

const Shape = enum(u8) { random, run, phrase, mixed };

fn buildShape(smith: *Smith, buf: []u8) usize {
    const shape = smith.value(Shape);
    const len = rangeAtMost(smith, 0, buf.len);
    if (len == 0) return 0;
    switch (shape) {
        .random => smith.bytes(buf[0..len]),
        .run => fastmem.set(u8, buf[0..len], smith.value(u8)),
        .phrase => {
            const phrase_len = rangeAtMost(smith, 1, @min(len, 64));
            smith.bytes(buf[0..phrase_len]);
            var i = phrase_len;
            while (i < len) : (i += phrase_len) {
                const n = @min(phrase_len, len - i);
                fastmem.copy(u8, buf[i..][0..n], buf[0..n]);
            }
        },
        .mixed => {
            var i: usize = 0;
            while (i < len) {
                const n = @min(rangeAtMost(smith, 1, 128), len - i);
                if (smith.boolWeighted(1, 1)) {
                    fastmem.set(u8, buf[i..][0..n], smith.value(u8));
                } else {
                    smith.bytes(buf[i..][0..n]);
                }
                i += n;
            }
        },
    }
    return len;
}

/// Structured round trips drive the three-position match scan, long overlap,
/// the 64 KiB segment transition, and literal-only output. The property is
/// identity, the documented compressed bound, and no decode overrun.
fn fuzzBlockRoundTrip(_: void, smith: *Smith) anyerror!void {
    var input_buf: [block_max]u8 = undefined;
    try blockRoundTrip(input_buf[0..buildShape(smith, &input_buf)]);
}

test "lz4 fuzz: block round trip" {
    try testing.fuzz({}, fuzzBlockRoundTrip, .{});
}

// ---------------------------------------------------------------------------
// Frame and streaming targets. These exercise the frame decoder, the
// round-trip options (linked/skippable/truncation shapes), the HC block
// levels, and the Reader lifecycle. Spec: docs/specs/lz4-frame-format.md.
// ---------------------------------------------------------------------------
const Io = std.Io;

/// A shared 8.1 MiB decode buffer: a fuzz target must not put a
/// `Reader.Buffer` on the stack.
var fuzz_reader_buffer: Reader.Buffer = undefined;

/// Arbitrary bytes into the one-shot frame decoder. Every outcome leaves the
/// bytes past the decoded length (or past the caller's target on an error)
/// untouched.
fn fuzzFrameDecode(_: void, smith: *Smith) anyerror!void {
    var source_buf: [8 * 1024]u8 = undefined;
    const source = source_buf[0..smith.slice(&source_buf)];
    const target_len = rangeAtMost(smith, 0, 32 * 1024);
    var window: [32 * 1024 + guard_len]u8 = undefined;
    sentinel.fill(window[0 .. target_len + guard_len]);
    if (decode.decompress(source, window[0..target_len])) |decoded_len| {
        try testing.expect(decoded_len <= target_len);
        try sentinel.expect(window[0 .. target_len + guard_len], decoded_len);
    } else |_| {
        for (window[target_len .. target_len + guard_len], target_len..) |byte, i| {
            try testing.expectEqual(sentinel.at(i), byte);
        }
    }
}

test "lz4 fuzz: frame decode" {
    try testing.fuzz({}, fuzzFrameDecode, .{});
}

/// Structured frame round trips across levels, block sizes, linked blocks,
/// checksum flags, content size, a leading skippable frame, and a strict
/// truncation that must fail.
fn fuzzFrameRoundTrip(_: void, smith: *Smith) anyerror!void {
    var source_buf: [8 * 1024]u8 = undefined;
    const source = source_buf[0..buildShape(smith, &source_buf)];
    const level_number = rangeAtMost(smith, 0, 2);
    const level: encode.Level = switch (level_number) {
        0 => .@"1",
        1 => .@"2",
        else => .@"3",
    };
    const block_size: encode.BlockSize = switch (rangeAtMost(smith, 0, 3)) {
        0 => .@"64KB",
        1 => .@"256KB",
        2 => .@"1MB",
        else => .@"4MB",
    };
    const options: encode.Options = .{
        .level = level,
        .block_size = block_size,
        .linked_blocks = smith.boolWeighted(1, 1),
        .block_checksum = smith.boolWeighted(1, 1),
        .content_checksum = smith.boolWeighted(3, 1),
        .store_content_size = smith.boolWeighted(3, 1),
    };
    var frame_buf: [encode.maxCompressedLength(8 * 1024)]u8 = undefined;
    const flen = try encode.compress(source, &frame_buf, options);

    var wrapped: [frame_buf.len + 16]u8 = undefined;
    var input: []const u8 = frame_buf[0..flen];
    if (smith.boolWeighted(1, 1)) {
        const user_len = rangeAtMost(smith, 0, 8);
        const magic_value: u32 = frame.skippable_magic_base +
            @as(u32, @intCast(rangeAtMost(smith, 0, 15)));
        common.writeInt(u32, wrapped[0..4], magic_value);
        common.writeInt(u32, wrapped[4..8], @intCast(user_len));
        smith.bytes(wrapped[8..][0..user_len]);
        fastmem.copy(u8, wrapped[8 + user_len ..][0..flen], frame_buf[0..flen]);
        input = wrapped[0 .. 8 + user_len + flen];
    }

    var window: [8 * 1024 + guard_len]u8 = undefined;
    sentinel.fill(&window);
    const n = try decode.decompress(input, window[0..source.len]);
    try testing.expectEqual(source.len, n);
    try testing.expectEqualSlices(u8, source, window[0..n]);
    try sentinel.expect(&window, n);

    // A strict prefix of the frame itself always fails closed.
    if (flen > 0) {
        const cut = rangeAtMost(smith, 0, flen - 1);
        sentinel.fill(&window);
        if (decode.decompress(frame_buf[0..cut], window[0..source.len])) |_| {
            return error.TestUnexpectedResult;
        } else |_| {}
        for (window[source.len..], source.len..) |byte, i| {
            try testing.expectEqual(sentinel.at(i), byte);
        }
    }
}

test "lz4 fuzz: frame round trip" {
    try testing.fuzz({}, fuzzFrameRoundTrip, .{});
}

/// HC levels 2-12 on small structured inputs: block encode/decode round trips,
/// the encoder tail rules, and the linked-history form.
fn fuzzHcRoundTrip(_: void, smith: *Smith) anyerror!void {
    var source_buf: [512]u8 = undefined;
    const source = source_buf[0..buildShape(smith, &source_buf)];
    const level_number = rangeAtMost(smith, 2, 12);
    const level = encode.Level.fromInt(@intCast(level_number)).?;
    var compressed: [encode.maxCompressedBlockLength(512)]u8 = undefined;
    const cn = try encode.compressBlockLevel(source, &compressed, level);
    try golden.expectEncoderBlock(source, compressed[0..cn]);

    var window: [512 + guard_len]u8 = undefined;
    sentinel.fill(window[0 .. source.len + guard_len]);
    const dn = try decode.decompressBlock(compressed[0..cn], window[0..source.len]);
    try testing.expectEqual(source.len, dn);
    try testing.expectEqualSlices(u8, source, window[0..dn]);
    try sentinel.expect(window[0 .. source.len + guard_len], dn);

    var next_buf: [256]u8 = undefined;
    const next = next_buf[0..smith.slice(&next_buf)];
    const linked_len = try encode.compressBlockWithHistory(next, &compressed, source, level);
    var linked_window: [256 + guard_len]u8 = undefined;
    sentinel.fill(linked_window[0 .. next.len + guard_len]);
    const linked_out = try decode.decompressBlockWithHistory(
        compressed[0..linked_len],
        linked_window[0..next.len],
        source,
    );
    try testing.expectEqual(next.len, linked_out);
    try testing.expectEqualSlices(u8, next, linked_window[0..linked_out]);
    try sentinel.expect(linked_window[0 .. next.len + guard_len], linked_out);
}

test "lz4 fuzz: HC round trip" {
    try testing.fuzz({}, fuzzHcRoundTrip, .{});
}

const ReaderOp = enum { peek, take, discard, stream };

fn readerOp(
    in: *Io.Reader,
    out: *Io.Writer,
    op: ReaderOp,
    n: usize,
) Io.Reader.StreamError!usize {
    return switch (op) {
        .peek => (try in.peek(n)).len,
        .take => (try in.take(n)).len,
        .discard => in.discard(.limited(n)),
        .stream => in.stream(out, .limited(n)),
    };
}

fn checkReaderOp(r: *Reader, output: *Io.Writer, op: ReaderOp, n: usize) !void {
    // Io.Reader serves buffered bytes before the terminal guard. A zero-limit
    // stream still reaches the guard, even with a full buffer.
    const buffered = r.reader.bufferedLen();
    const served = switch (op) {
        .peek, .take, .discard => if (n <= buffered) n else 0,
        .stream => @min(n, buffered),
    };
    const state = r.state;
    const detail = r.err;
    const result = readerOp(&r.reader, output, op, n);
    if (served != 0 or (n == 0 and state == .streaming)) {
        try testing.expectEqual(served, try result);
        try testing.expectEqual(state, r.state);
        try testing.expectEqual(detail, r.err);
    } else if (result) |count| {
        try testing.expectEqual(State.streaming, state);
        try testing.expectEqual(State.streaming, r.state);
        try testing.expect(r.err == null);
        try testing.expect(count <= n);
    } else |err| try checkReaderEnd(r, state, detail, err);
}

fn checkReaderEnd(
    r: *const Reader,
    state: State,
    detail: ?Reader.Error,
    err: Io.Reader.StreamError,
) !void {
    if (state != .streaming) {
        try testing.expectEqual(state, r.state);
        try testing.expectEqual(detail, r.err);
    }
    switch (err) {
        error.EndOfStream => {
            try testing.expectEqual(State.done, r.state);
            try testing.expect(r.err == null);
        },
        error.ReadFailed => {
            try testing.expectEqual(State.failed, r.state);
            try testing.expect(r.err != null);
            try testing.expect(r.err.? != error.EndOfStream);
        },
        error.WriteFailed => return err,
    }
}

/// Drive a Reader over a generated frame (occasionally skippable-wrapped or
/// corrupted) with a small chunked input buffer and random consumer
/// operations, checking the sticky lifecycle after every call and at the end.
fn fuzzReaderLifecycle(_: void, smith: *Smith) anyerror!void {
    var source_buf: [1024]u8 = undefined;
    const source = source_buf[0..buildShape(smith, &source_buf)];
    const level: encode.Level = if (smith.boolWeighted(1, 3)) .@"2" else .@"1";
    var frame_buf: [encode.maxCompressedLength(1024)]u8 = undefined;
    const flen = try encode.compress(source, &frame_buf, .{
        .level = level,
        .linked_blocks = smith.boolWeighted(1, 1),
        .block_checksum = smith.boolWeighted(1, 1),
        .content_checksum = smith.boolWeighted(3, 1),
    });

    var input_buf: [frame_buf.len + 16]u8 = undefined;
    var input_len: usize = flen;
    if (smith.boolWeighted(1, 1)) {
        const user_len = rangeAtMost(smith, 0, 8);
        common.writeInt(u32, input_buf[0..4], frame.skippable_magic_base);
        common.writeInt(u32, input_buf[4..8], @intCast(user_len));
        smith.bytes(input_buf[8..][0..user_len]);
        fastmem.copy(u8, input_buf[8 + user_len ..][0..flen], frame_buf[0..flen]);
        input_len = 8 + user_len + flen;
    } else {
        fastmem.copy(u8, input_buf[0..flen], frame_buf[0..flen]);
    }
    if (smith.boolWeighted(1, 3) and input_len > 0) {
        input_buf[rangeAtMost(smith, 0, input_len - 1)] ^= smith.value(u8);
    }
    const input = input_buf[0..input_len];

    var chunked_buf: [32]u8 = undefined;
    var inner: Io.Reader = .fixed(input);
    var chunked: Io.Reader.Limited = .init(&inner, .unlimited, &chunked_buf);
    var r: Reader = .init(&chunked.interface, &fuzz_reader_buffer);
    var sink: Io.Writer.Discarding = .init(&.{});
    var out_buf: [1024]u8 = undefined;
    var out: Io.Writer = .fixed(&out_buf);

    const ops = rangeAtMost(smith, 1, 6);
    for (0..ops) |_| {
        switch (rangeAtMost(smith, 0, 4)) {
            0 => try checkReaderOp(&r, &out, .stream, 0),
            1 => try checkReaderOp(&r, &out, .peek, rangeAtMost(smith, 1, 64)),
            2 => try checkReaderOp(&r, &out, .take, rangeAtMost(smith, 1, 32)),
            3 => try checkReaderOp(&r, &out, .discard, rangeAtMost(smith, 1, 64)),
            else => try checkReaderOp(&r, &out, .stream, rangeAtMost(smith, 1, 128)),
        }
    }
    const state = r.state;
    const detail = r.err;
    // streamRemaining translates EndOfStream to success.
    const end = if (r.reader.streamRemaining(&sink.writer)) |_| error.EndOfStream else |err| err;
    try checkReaderEnd(&r, state, detail, end);
    try testing.expect(inner.seek <= input.len);
}

test "lz4 fuzz: Reader lifecycle" {
    try testing.fuzz({}, fuzzReaderLifecycle, .{});
}

// docs/specs/lz4-frame-format.md, "EndMark" and "Content Checksum".
// A peek past the footer leaves the entire block in the reader buffer.
fn expectBufferedFooter(detail: ?Reader.Error) !void {
    const plain = "abcd";
    var bytes: [encode.maxCompressedLength(plain.len)]u8 = undefined;
    const len = try encode.compress(plain, &bytes, .{ .content_checksum = true });
    if (detail != null) bytes[len - 1] ^= 1;
    var input: Io.Reader = .fixed(bytes[0..len]);
    var r: Reader = .init(&input, &fuzz_reader_buffer);
    var target: [plain.len + guard_len]u8 = undefined;
    sentinel.fill(&target);
    var out: Io.Writer = .fixed(&target);

    const terminal: Io.Reader.Error = if (detail == null) error.EndOfStream else error.ReadFailed;
    const state: State = if (detail == null) .done else .failed;
    try testing.expectError(terminal, r.reader.peek(plain.len + 1));
    try testing.expectEqual(state, r.state);
    try testing.expectEqual(detail, r.err);
    try testing.expectEqualSlices(u8, plain, r.reader.buffered());
    try checkReaderOp(&r, &out, .peek, 1);
    try checkReaderOp(&r, &out, .stream, 0);
    try checkReaderOp(&r, &out, .take, 1);
    try checkReaderOp(&r, &out, .discard, 1);
    try checkReaderOp(&r, &out, .stream, plain.len);
    try testing.expectEqualStrings("cd", target[0..out.end]);
    try sentinel.expect(&target, out.end);
    try testing.expectError(terminal, r.reader.peek(1));
    try testing.expectEqual(state, r.state);
    try testing.expectEqual(detail, r.err);
}

test "lz4 reader model: buffered bytes after a clean footer" {
    try expectBufferedFooter(null);
}

test "lz4 reader model: buffered bytes after a bad checksum" {
    try expectBufferedFooter(error.WrongChecksum);
}
