//! lz4.Reader: a decompressing `Io.Reader` over one LZ4 standard frame.
//!
//! `init` wraps the input `Io.Reader` and a caller-provided `Buffer`; read
//! through `&r.reader`. Leading skippable frames are skipped transparently;
//! decoded bytes are served straight from `buffer.decoded`, and blocks are
//! decoded into it as the consumer asks for more. The footer (EndMark, optional
//! content checksum, and optional content size) is verified once at the frame
//! end: the reader reports `error.EndOfStream` only after it matches. `input`
//! is consumed exactly through the footer's last byte, so bytes after the
//! frame stay unread.
//!
//! `streamFrame` and `streamAll` are one-call pumps for one frame and for a
//! file of concatenated frames and skippable frames. The lifecycle, error
//! recording, and `Io.Reader` entry points are the shared reader machinery's
//! (`src/internal/reader.zig`); this file supplies the frame decoder.
//!
//! Format: docs/specs/lz4-frame-format.md.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;

const fastmem = @import("fastmem");
const fixtures = @import("fixtures");

const internal = @import("../internal/root.zig");
const State = internal.reader.State;
const sentinel = internal.sentinel;
const common = @import("common.zig");
const readInt = common.readInt;
const decode = @import("decode.zig");
const encode = @import("encode.zig");
const frame = @import("frame.zig");
const max_block_size = frame.max_frame_block_size;
const source_view = @import("source.zig");
/// The linked-block history length, the format's match window.
const history_size = source_view.window_size;
const xxh32 = @import("xxh32.zig");

/// The caller-provided buffer: 4 MiB of compressed block staging, 4 MiB of
/// decoded serving space, and 64 KiB of linked history. About 8.1 MiB; keep it
/// in static or heap storage, not on the stack.
pub const Buffer = struct {
    compressed: [max_block_size]u8,
    decoded: [max_block_size]u8,
    history: [history_size]u8,
};

/// The failures a reader records in `err`: the one-shot frame vocabulary
/// without `BufferTooSmall`, plus `StreamTooLong`, `ReadFailed`, and
/// `EndOfStream`.
pub const Error = frame.ReaderError;

/// The `Io.Reader` interface: read through `&r.reader`.
reader: Io.Reader,
/// The frame's input. The header, block headers, compressed payloads, and
/// footer are read from it directly; the serving buffer is separate.
input: *Io.Reader,
/// The caller-provided working space.
buffer: *Buffer,
/// The stream lifecycle (`src/internal/reader.zig`): `streaming` until the
/// footer is verified (`done`) or a failure sticks (`failed`, details in
/// `err`).
state: State,
/// Detailed error once `state == .failed`; the interface reports
/// `error.ReadFailed`.
err: ?Error,
/// Whether the header has been parsed (`blocks` is the frame body).
phase: enum { header, blocks },
/// The parsed frame descriptor.
header: frame.Header,
/// Header assembly scratch (magic through HC).
header_buf: [frame.max_header_len]u8,
/// The content checksum state (XXH32, seed 0) folded over decoded bytes.
content_checksum: xxh32.State,
/// Total decoded bytes so far, for the content-size check.
decoded_total: u64,
/// Bytes of linked history kept in `buffer.history` (0..history_len).
history_len: usize,
/// Whether at least one valid skippable frame preceded the current position;
/// a skippable-only flow ends cleanly instead of reporting `Truncated`.
saw_skippable: bool,

const Reader = @This();

const Hooks = internal.reader.VTable(Reader, pump, rebase);

/// Create a reader for one LZ4 standard frame read from `input`, decoding
/// through `buffer`. Read through `&r.reader` (`stream`, the `read` family,
/// the `peek` family).
///
/// Leading skippable frames are skipped. At the end of the frame the reader
/// verifies the optional content checksum and content size and then returns
/// `error.EndOfStream`. A malformed header, block, or footer, or a failure of
/// `input`, returns `error.ReadFailed` (and keeps returning it) with the
/// specific error in `err`. `input` is consumed exactly through the frame
/// footer's last byte, so bytes after the frame are left unread. An empty
/// input is `Truncated`; a flow of valid skippable frames with no standard
/// frame ends cleanly with zero decoded bytes.
///
/// A `peek` or `take` larger than the 4 MiB serving region (`buffer.decoded`),
/// or one that would need a fresh block beside unconsumed bytes, fails with
/// `error.ReadFailed` and `err == .StreamTooLong`. `input` needs a buffer of
/// at least one byte. Do not move the reader once you have started using it.
pub fn init(input: *Io.Reader, buffer: *Buffer) Reader {
    return .{
        .reader = .{
            .buffer = buffer.decoded[0..],
            .seek = 0,
            .end = 0,
            .vtable = &Hooks.vtable,
        },
        .input = input,
        .buffer = buffer,
        .state = .streaming,
        .err = null,
        .phase = .header,
        .header = undefined,
        .header_buf = undefined,
        .content_checksum = xxh32.State.init(0),
        .decoded_total = 0,
        .history_len = 0,
        .saw_skippable = false,
    };
}

/// Decode one standard frame from `in` into `out` using `buffer`, and return
/// the number of decoded bytes written. Leading skippable frames are skipped;
/// `in` is consumed exactly through the frame footer's last byte, so anything
/// after the frame stays unread. An empty `in` is an error (it holds no frame);
/// a skippable-only flow decodes zero bytes.
///
/// Failures are reported as `error.ReadFailed` (a malformed frame or a failing
/// `in`; drive a `Reader` for the detail) or `error.WriteFailed` (a failing
/// `out`). Does not allocate; `buffer` is the caller's `Reader.Buffer`.
pub fn streamFrame(
    in: *Io.Reader,
    out: *Io.Writer,
    buffer: *Buffer,
) Io.Reader.StreamRemainingError!usize {
    var rr: Reader = .init(in, buffer);
    return rr.reader.streamRemaining(out);
}

/// Decode every frame in `in` into `out` using `buffer`, and return the total
/// decoded bytes written. Concatenated standard frames and skippable frames
/// are walked to the input's end; an empty input or a skippable-only input
/// decodes zero bytes. Any other bytes where a frame should start fail
/// `error.ReadFailed` (the detail in a fresh `Reader` is `BadMagic`);
/// truncation and checksum failures are reported the same way.
///
/// Failures are `error.ReadFailed` (input) or `error.WriteFailed` (output).
/// Does not allocate; `buffer` is the caller's `Reader.Buffer`.
pub fn streamAll(
    in: *Io.Reader,
    out: *Io.Writer,
    buffer: *Buffer,
) Io.Reader.StreamRemainingError!usize {
    var served: usize = 0;
    while (true) {
        // A clean end between frames is the input's end; any byte where a
        // frame should start is parsed as one, so garbage returns an error.
        _ = in.peekByte() catch |err| switch (err) {
            error.EndOfStream => return served,
            else => |e| return e,
        };
        var rr: Reader = .init(in, buffer);
        served += try rr.reader.streamRemaining(out);
    }
}

fn readExact(input: *Io.Reader, target: []u8) Error!void {
    if (target.len == 0) return;
    input.readSliceAll(target) catch |err| switch (err) {
        error.EndOfStream => return error.Truncated,
        error.ReadFailed => return error.ReadFailed,
    };
}

/// Move the buffered decoded bytes to the front of the serving region, so
/// `seek` is zero and `end` is the count still buffered.
fn compact(r: *Reader) void {
    const buffered = r.reader.end - r.reader.seek;
    if (r.reader.seek > 0) {
        if (buffered > 0) {
            fastmem.move(
                u8,
                r.reader.buffer[0..buffered],
                r.reader.buffer[r.reader.seek..r.reader.end],
            );
        }
        r.reader.seek = 0;
        r.reader.end = buffered;
    }
}

/// Parse the frame header after any leading skippable frames. A flow that
/// ends after skippable frames is a clean `EndOfStream`; an empty input is
/// `Truncated`.
fn readFrameHeader(r: *Reader) Error!void {
    while (true) {
        var magic_bytes: [4]u8 = undefined;
        const got = r.input.readSliceShort(&magic_bytes) catch return error.ReadFailed;
        if (got == 0) {
            if (r.saw_skippable) return error.EndOfStream;
            return error.Truncated;
        }
        if (got < 4) return error.Truncated;
        const raw = readInt(u32, &magic_bytes);
        switch (frame.classifyMagic(raw)) {
            .standard => {
                fastmem.copy(u8, r.header_buf[0..4], magic_bytes[0..4]);
                var flags: [2]u8 = undefined;
                try readExact(r.input, &flags);
                fastmem.copy(u8, r.header_buf[4..6], flags[0..2]);
                const total = frame.headerLenFromFlg(flags[0]);
                try readExact(r.input, r.header_buf[6..total]);
                r.header = frame.parseHeader(r.header_buf[0..total]) catch |err| switch (err) {
                    error.BufferTooSmall => unreachable,
                    else => |e| return e,
                };
                r.phase = .blocks;
                r.content_checksum = xxh32.State.init(0);
                r.decoded_total = 0;
                r.history_len = 0;
                return;
            },
            .skippable => {
                var size_bytes: [4]u8 = undefined;
                try readExact(r.input, &size_bytes);
                const size = readInt(u32, &size_bytes);
                r.input.discardAll64(size) catch |err| switch (err) {
                    error.EndOfStream => return error.Truncated,
                    error.ReadFailed => return error.ReadFailed,
                };
                r.saw_skippable = true;
            },
            .legacy => return error.LegacyFrameUnsupported,
            .unknown => return error.BadMagic,
        }
    }
}

/// Read and handle the next block header, or the footer at the EndMark.
/// Appends decoded bytes to the serving region and returns how many were
/// added; a verified footer returns `error.EndOfStream` (the clean end).
fn decodeBlockOrFooter(r: *Reader) Error!usize {
    var header_bytes: [4]u8 = undefined;
    try readExact(r.input, &header_bytes);
    const raw = readInt(u32, &header_bytes);
    const block_header = frame.parseBlockHeader(raw);
    switch (block_header.kind) {
        .end_mark => {
            if (r.header.content_checksum) {
                var crc_bytes: [4]u8 = undefined;
                try readExact(r.input, &crc_bytes);
                const want = readInt(u32, &crc_bytes);
                if (r.content_checksum.final() != want) return error.WrongChecksum;
            }
            if (r.header.content_size) |want_size| {
                if (r.decoded_total != want_size) return error.WrongContentSize;
            }
            return error.EndOfStream;
        },
        .uncompressed, .compressed => {
            const size: usize = @intCast(block_header.size);
            if (size > r.header.block_max_size) return error.BlockTooLarge;
            const block_data = r.buffer.compressed[0..size];
            try readExact(r.input, block_data);
            if (r.header.block_checksum) {
                var crc_bytes: [4]u8 = undefined;
                try readExact(r.input, &crc_bytes);
                const want = readInt(u32, &crc_bytes);
                if (frame.blockChecksum(block_data) != want) {
                    return error.WrongBlockChecksum;
                }
            }

            compact(r);
            const out_at = r.reader.end;
            const remaining = r.buffer.decoded.len - out_at;
            var written: usize = 0;
            if (block_header.kind == .uncompressed) {
                if (size > remaining) return error.StreamTooLong;
                fastmem.copy(
                    u8,
                    r.buffer.decoded[out_at..][0..size],
                    r.buffer.compressed[0..size],
                );
                written = size;
            } else {
                const cap = @min(remaining, r.header.block_max_size);
                const target_slice = r.buffer.decoded[out_at..][0..cap];
                const result = if (r.header.block_independent)
                    decode.decompressBlockBounded(block_data, target_slice)
                else
                    decode.decompressBlockWithHistory(
                        block_data,
                        target_slice,
                        r.buffer.history[0..r.history_len],
                    );
                written = result catch |err| switch (err) {
                    error.BufferTooSmall => {
                        if (r.header.block_max_size <= remaining) return error.BlockTooLarge;
                        return error.StreamTooLong;
                    },
                    error.DecompressionFailed => return error.DecompressionFailed,
                    else => |e| return e,
                };
            }

            const new_bytes = r.buffer.decoded[out_at..][0..written];
            if (r.header.content_checksum) r.content_checksum.update(new_bytes);
            r.decoded_total +%= @intCast(written);
            if (!r.header.block_independent) {
                source_view.updateHistory(&r.buffer.history, &r.history_len, new_bytes);
            }
            r.reader.end = out_at + written;
            return written;
        },
    }
}

/// The fill the generated entries call: the header once, then one block or
/// the footer per call. Returns the bytes appended to the serving region (may
/// be zero, for the header or an empty block); `error.EndOfStream` is the
/// verified clean end and other errors are details for `record`.
fn fill(r: *Reader) Error!usize {
    return switch (r.phase) {
        .header => {
            try readFrameHeader(r);
            return 0;
        },
        .blocks => return decodeBlockOrFooter(r),
    };
}

/// The one place a detailed failure becomes the interface's coarse error: the
/// clean end sets `done` and stays `error.EndOfStream`; anything else sticks
/// through `fail` with the detail kept in `err`.
fn record(r: *Reader, result: Error!usize) Io.Reader.Error!usize {
    return result catch |err| switch (err) {
        error.EndOfStream => {
            r.state = .done;
            return error.EndOfStream;
        },
        else => return internal.reader.fail(Error, &r.state, &r.err, err),
    };
}

fn pump(r: *Reader) Io.Reader.Error!usize {
    return record(r, fill(r));
}

/// Make room for `capacity` contiguous bytes by compacting the buffered
/// decoded bytes. A request beyond the serving region fails stickily with
/// `StreamTooLong`; it never asserts. The footer check needs no special case
/// here: the fill loop that follows a rebase pumps through `decodeBlockOrFooter`
/// and so reaches the footer through its one verification.
fn rebase(r: *Reader, capacity: usize) Io.Reader.RebaseError!void {
    if (capacity > r.reader.buffer.len) {
        return internal.reader.fail(Error, &r.state, &r.err, error.StreamTooLong);
    }
    compact(r);
}

// ---------------------------------------------------------------------------
// Tests. Spec: docs/specs/lz4-frame-format.md. Every decode is sentinel-checked.
// ---------------------------------------------------------------------------

/// Decode `r` into `target` through a fixed writer, returning the length.
fn decodeInto(r: *Io.Reader, target: []u8) !usize {
    var w: Io.Writer = .fixed(target);
    _ = try r.streamRemaining(&w);
    return w.end;
}

/// Encode `source` with `options`, append marker bytes, decode through a
/// `Reader`, and expect identity, the exact frame boundary, and the sentinel
/// tail untouched.
fn roundTrip(source: []const u8, options: encode.Options) !void {
    const gpa = testing.allocator;
    const compressed = try gpa.alloc(u8, encode.maxCompressedLength(source.len));
    defer gpa.free(compressed);
    const frame_len = try encode.compress(source, compressed, options);
    const markers = 8;
    const framed = try gpa.alloc(u8, frame_len + markers);
    defer gpa.free(framed);
    fastmem.copy(u8, framed[0..frame_len], compressed[0..frame_len]);
    fastmem.set(u8, framed[frame_len..], 0xaa);

    const target = try gpa.alloc(u8, source.len + @as(usize, sentinel.len));
    defer gpa.free(target);
    sentinel.fill(target);
    const rbuf = try gpa.create(Buffer);
    defer gpa.destroy(rbuf);
    var fixed_in: Io.Reader = .fixed(framed);
    var r: Reader = .init(&fixed_in, rbuf);
    const n = try decodeInto(&r.reader, target[0..source.len]);
    try testing.expectEqual(source.len, n);
    try testing.expectEqualSlices(u8, source, target[0..n]);
    try sentinel.expect(target, n);
    try testing.expectEqual(frame_len, fixed_in.seek);
    try testing.expectEqual(@as(?Error, null), r.err);
    var sink: Io.Writer.Discarding = .init(&.{});
    try testing.expectError(error.EndOfStream, r.reader.stream(&sink.writer, .unlimited));
    try testing.expectError(error.EndOfStream, r.reader.stream(&sink.writer, .unlimited));
}

test "Reader: buffer size and error vocabulary" {
    // docs/specs/lz4-frame-format.md, "Frame Descriptor": 4 MiB compressed
    // staging + 4 MiB serving region + 64 KiB history.
    try testing.expectEqual(@as(usize, 8_454_144), @sizeOf(Buffer));
    const mine = @typeInfo(Error).error_set.error_names.?;
    for (@typeInfo(decode.DecompressError).error_set.error_names.?) |want| {
        if (std.mem.eql(u8, want, "BufferTooSmall")) continue;
        var found = false;
        for (mine) |entry| {
            if (std.mem.eql(u8, entry, want)) found = true;
        }
        try testing.expect(found);
    }
    for ([_][]const u8{ "StreamTooLong", "ReadFailed", "EndOfStream" }) |extra| {
        var found = false;
        for (mine) |entry| {
            if (std.mem.eql(u8, entry, extra)) found = true;
        }
        try testing.expect(found);
    }
}

test "Reader: round-trips independent and linked frames across block sizes" {
    const gpa = testing.allocator;
    const phrase = "the quick brown fox jumps over the lazy dog. ";
    const lengths = [_]usize{ 0, 1, 12, 64 * 1024 - 1, 64 * 1024, 64 * 1024 + 1, 200_000 };
    for (lengths) |len| {
        const source = try gpa.alloc(u8, len);
        defer gpa.free(source);
        for (source, 0..) |*byte, i| byte.* = @truncate(i *% 31 +% i / 97);
        try roundTrip(source, .{});
        try roundTrip(source, .{ .block_checksum = true, .store_content_size = false });
        try roundTrip(source, .{ .level = .@"9" });
    }
    const linked = try gpa.alloc(u8, 150_000);
    defer gpa.free(linked);
    for (linked, 0..) |*byte, i| byte.* = phrase[i % phrase.len];
    try roundTrip(linked, .{ .linked_blocks = true, .block_checksum = true });
    try roundTrip(linked, .{ .linked_blocks = true, .level = .@"9" });
    try roundTrip(linked, .{ .block_size = .@"4MB", .block_checksum = true });
}

test "Reader: skippable frames, streamFrame, and streamAll" {
    // docs/specs/lz4-frame-format.md, "Skippable Frames", "Frame
    // Concatenation": streamAll walks every frame; streamFrame decodes one
    // frame and leaves the next unread.
    const gpa = testing.allocator;
    const rbuf = try gpa.create(Buffer);
    defer gpa.destroy(rbuf);
    const first = try gpa.alloc(u8, encode.maxCompressedLength(11));
    defer gpa.free(first);
    const f1_len = try encode.compress("hello world", first, .{});
    const second_src = "second frame body";
    const second = try gpa.alloc(u8, encode.maxCompressedLength(second_src.len));
    defer gpa.free(second);
    const f2_len = try encode.compress(second_src, second, .{});
    const skippable = "\x50\x2a\x4d\x18\x03\x00\x00\x00xyz";
    const all = try gpa.alloc(u8, skippable.len + f1_len + f2_len);
    defer gpa.free(all);
    fastmem.copy(u8, all[0..skippable.len], skippable);
    fastmem.copy(u8, all[skippable.len..][0..f1_len], first[0..f1_len]);
    fastmem.copy(u8, all[skippable.len + f1_len ..][0..f2_len], second[0..f2_len]);

    var fixed_in: Io.Reader = .fixed(all);
    var out1: Io.Writer.Allocating = .init(gpa);
    defer out1.deinit();
    try testing.expectEqual(@as(usize, 11), try streamFrame(&fixed_in, &out1.writer, rbuf));
    try testing.expectEqualSlices(u8, "hello world", out1.written());
    try testing.expectEqual(skippable.len + f1_len, fixed_in.seek);
    var out2: Io.Writer.Allocating = .init(gpa);
    defer out2.deinit();
    try testing.expectEqual(
        second_src.len,
        try streamFrame(&fixed_in, &out2.writer, rbuf),
    );
    try testing.expectEqualSlices(u8, second_src, out2.written());
    try testing.expectEqual(all.len, fixed_in.seek);
    try testing.expectError(error.ReadFailed, streamFrame(&fixed_in, &out2.writer, rbuf));

    var walk_in: Io.Reader = .fixed(all);
    var walk_out: Io.Writer.Allocating = .init(gpa);
    defer walk_out.deinit();
    try testing.expectEqual(
        11 + second_src.len,
        try streamAll(&walk_in, &walk_out.writer, rbuf),
    );
    try testing.expectEqual(all.len, walk_in.seek);
    try testing.expectEqualStrings("hello worldsecond frame body", walk_out.written());

    var empty_in: Io.Reader = .fixed("");
    var empty_out: Io.Writer.Allocating = .init(gpa);
    defer empty_out.deinit();
    try testing.expectEqual(@as(usize, 0), try streamAll(&empty_in, &empty_out.writer, rbuf));
    var skippable_only: Io.Reader = .fixed(skippable);
    var skip_out: Io.Writer.Allocating = .init(gpa);
    defer skip_out.deinit();
    try testing.expectEqual(
        @as(usize, 0),
        try streamAll(&skippable_only, &skip_out.writer, rbuf),
    );
    try testing.expectEqual(skippable.len, skippable_only.seek);

    const garbage = "\x00\x00\x00\x00";
    const trailing = try gpa.alloc(u8, all.len + garbage.len);
    defer gpa.free(trailing);
    fastmem.copy(u8, trailing[0..all.len], all);
    fastmem.copy(u8, trailing[all.len..], garbage);
    var bad_in: Io.Reader = .fixed(trailing);
    var bad_out: Io.Writer.Allocating = .init(gpa);
    defer bad_out.deinit();
    try testing.expectError(error.ReadFailed, streamAll(&bad_in, &bad_out.writer, rbuf));
}

test "Reader: skippable-only input ends cleanly and empty input is Truncated" {
    const gpa = testing.allocator;
    const rbuf = try gpa.create(Buffer);
    defer gpa.destroy(rbuf);
    const skippable = "\x50\x2a\x4d\x18\x03\x00\x00\x00xyz";
    var skip_in: Io.Reader = .fixed(skippable);
    var r: Reader = .init(&skip_in, rbuf);
    var sink: Io.Writer.Discarding = .init(&.{});
    try testing.expectEqual(@as(usize, 0), try r.reader.streamRemaining(&sink.writer));
    try testing.expectEqual(State.done, r.state);
    try testing.expectEqual(@as(?Error, null), r.err);
    try testing.expectEqual(skippable.len, skip_in.seek);
    try testing.expectError(error.EndOfStream, r.reader.stream(&sink.writer, .unlimited));

    var empty_in: Io.Reader = .fixed("");
    var empty_reader: Reader = .init(&empty_in, rbuf);
    try testing.expectError(error.ReadFailed, empty_reader.reader.streamRemaining(&sink.writer));
    try testing.expectEqual(Error.Truncated, empty_reader.err.?);
    try testing.expectEqual(State.failed, empty_reader.state);
    try testing.expectError(error.ReadFailed, empty_reader.reader.stream(&sink.writer, .unlimited));

    var trunc_in: Io.Reader = .fixed("\x50\x2a\x4d\x18\x0a\x00\x00\x0012345");
    var trunc_reader: Reader = .init(&trunc_in, rbuf);
    try testing.expectError(error.ReadFailed, trunc_reader.reader.streamRemaining(&sink.writer));
    try testing.expectEqual(Error.Truncated, trunc_reader.err.?);
}

test "Reader: footer checksum, content size, and block checksum failures" {
    // docs/specs/lz4-frame-format.md, "General Structure — Content Checksum",
    // "Frame Descriptor — Content Size", "Data Blocks — Block checksum".
    const gpa = testing.allocator;
    const rbuf = try gpa.create(Buffer);
    defer gpa.destroy(rbuf);
    const source = "the quick brown fox jumps over the lazy dog";
    const frame_bytes = try gpa.alloc(u8, encode.maxCompressedLength(source.len));
    defer gpa.free(frame_bytes);
    const flen = try encode.compress(source, frame_bytes, .{});
    const bad = try gpa.alloc(u8, encode.maxCompressedLength(source.len));
    defer gpa.free(bad);

    // Content checksum mismatch.
    fastmem.copy(u8, bad, frame_bytes[0..flen]);
    bad[flen - 1] ^= 0x01;
    {
        var in: Io.Reader = .fixed(bad);
        var r: Reader = .init(&in, rbuf);
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try testing.expectError(error.ReadFailed, r.reader.streamRemaining(&out.writer));
        try testing.expectEqual(Error.WrongChecksum, r.err.?);
        try testing.expectEqualSlices(u8, source, out.written());
    }

    // Content size mismatch (tamper the field, recompute the header checksum).
    fastmem.copy(u8, bad, frame_bytes[0..flen]);
    bad[6] ^= 0x01;
    bad[14] = frame.headerChecksum(bad[4..14]);
    {
        var in: Io.Reader = .fixed(bad);
        var r: Reader = .init(&in, rbuf);
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try testing.expectError(error.ReadFailed, r.reader.streamRemaining(&out.writer));
        try testing.expectEqual(Error.WrongContentSize, r.err.?);
    }

    // Block checksum mismatch: no content size or content checksum, block
    // checksum at offset 7 + 4 + 11 = 22.
    const block_options: encode.Options = .{
        .block_checksum = true,
        .content_checksum = false,
        .store_content_size = false,
    };
    const blen = try encode.compress("hello world", frame_bytes, block_options);
    try testing.expectEqual(@as(usize, 7 + 4 + 11 + 4 + 4), blen);
    fastmem.copy(u8, bad[0..blen], frame_bytes[0..blen]);
    bad[22] ^= 0x01;
    {
        var in: Io.Reader = .fixed(bad[0..blen]);
        var r: Reader = .init(&in, rbuf);
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try testing.expectError(error.ReadFailed, r.reader.streamRemaining(&out.writer));
        try testing.expectEqual(Error.WrongBlockChecksum, r.err.?);
    }
}

test "Reader: truncation fails at every prefix and bad magics are named" {
    const gpa = testing.allocator;
    const rbuf = try gpa.create(Buffer);
    defer gpa.destroy(rbuf);
    const source = "hello world";
    const frame_bytes = try gpa.alloc(u8, encode.maxCompressedLength(source.len));
    defer gpa.free(frame_bytes);
    const flen = try encode.compress(source, frame_bytes, .{});
    var sink: Io.Writer.Discarding = .init(&.{});
    for (0..flen) |prefix| {
        var in: Io.Reader = .fixed(frame_bytes[0..prefix]);
        var r: Reader = .init(&in, rbuf);
        try testing.expectError(error.ReadFailed, r.reader.streamRemaining(&sink.writer));
        try testing.expectEqual(Error.Truncated, r.err.?);
    }

    var bad_magic: [128]u8 = undefined;
    fastmem.copy(u8, bad_magic[0..flen], frame_bytes[0..flen]);
    bad_magic[0] = 0x00;
    var magic_in: Io.Reader = .fixed(bad_magic[0..flen]);
    var magic_reader: Reader = .init(&magic_in, rbuf);
    try testing.expectError(error.ReadFailed, magic_reader.reader.streamRemaining(&sink.writer));
    try testing.expectEqual(Error.BadMagic, magic_reader.err.?);

    const legacy = "\x02\x21\x4c\x18";
    var legacy_in: Io.Reader = .fixed(legacy);
    var legacy_reader: Reader = .init(&legacy_in, rbuf);
    try testing.expectError(
        error.ReadFailed,
        legacy_reader.reader.streamRemaining(&sink.writer),
    );
    try testing.expectEqual(Error.LegacyFrameUnsupported, legacy_reader.err.?);
}

test "Reader: an over-the-end request still checks the footer" {
    // The rebase path: a request for 4 MiB after consuming part of the frame
    // compacts the serving region and then pumps to the footer. A clean
    // EndOfStream always means the footer was verified.
    const gpa = testing.allocator;
    const rbuf = try gpa.create(Buffer);
    defer gpa.destroy(rbuf);
    const phrase = "the quick brown fox jumps over the lazy dog. ";
    const source = try gpa.alloc(u8, 400);
    defer gpa.free(source);
    for (source, 0..) |*byte, i| byte.* = phrase[i % phrase.len];
    const frame_bytes = try gpa.alloc(u8, encode.maxCompressedLength(source.len));
    defer gpa.free(frame_bytes);
    const flen = try encode.compress(source, frame_bytes, .{});

    {
        var in: Io.Reader = .fixed(frame_bytes[0..flen]);
        var r: Reader = .init(&in, rbuf);
        _ = try r.reader.take(4);
        try testing.expectError(error.EndOfStream, r.reader.peek(4 * 1024 * 1024));
        try testing.expectEqual(flen, in.seek);
        try testing.expectEqual(State.done, r.state);
        try testing.expectEqual(@as(?Error, null), r.err);
    }

    for (0..4) |at| {
        var bad = try gpa.alloc(u8, flen);
        defer gpa.free(bad);
        fastmem.copy(u8, bad, frame_bytes[0..flen]);
        bad[flen - 4 + at] ^= 0x01;
        var in: Io.Reader = .fixed(bad);
        var r: Reader = .init(&in, rbuf);
        _ = try r.reader.take(4);
        try testing.expectError(
            error.ReadFailed,
            r.reader.peek(4 * 1024 * 1024),
        );
        try testing.expectEqual(Error.WrongChecksum, r.err.?);
        try testing.expectEqual(State.failed, r.state);
    }
}

test "Reader: a contiguous request past the serving region fails StreamTooLong" {
    const gpa = testing.allocator;
    const rbuf = try gpa.create(Buffer);
    defer gpa.destroy(rbuf);
    const source = "the quick brown fox jumps over the lazy dog. ";
    const frame_bytes = try gpa.alloc(u8, encode.maxCompressedLength(source.len));
    defer gpa.free(frame_bytes);
    const flen = try encode.compress(source, frame_bytes, .{});
    var in: Io.Reader = .fixed(frame_bytes[0..flen]);
    var r: Reader = .init(&in, rbuf);
    try testing.expectError(error.ReadFailed, r.reader.peek(@sizeOf(Buffer)));
    try testing.expectEqual(Error.StreamTooLong, r.err.?);
    try testing.expectEqual(State.failed, r.state);
    try testing.expectError(error.ReadFailed, r.reader.peek(1));
    // A request within the 4 MiB serving region past the frame's end reaches
    // the footer cleanly and reports EndOfStream.
    var good_in: Io.Reader = .fixed(frame_bytes[0..flen]);
    var good: Reader = .init(&good_in, rbuf);
    try testing.expectError(
        error.EndOfStream,
        good.reader.peek(1024 * 1024),
    );
    try testing.expectEqual(@as(?Error, null), good.err);
    try testing.expectEqual(State.done, good.state);
}

test "Reader: a zero-length poll does not fail the stream" {
    const gpa = testing.allocator;
    const rbuf = try gpa.create(Buffer);
    defer gpa.destroy(rbuf);
    const frame_bytes = try gpa.alloc(u8, encode.maxCompressedLength(4));
    defer gpa.free(frame_bytes);
    const flen = try encode.compress("poll", frame_bytes, .{});
    var in: Io.Reader = .fixed(frame_bytes[0..flen]);
    var r: Reader = .init(&in, rbuf);
    _ = try r.reader.peek(1);
    var sink: Io.Writer.Discarding = .init(&.{});
    try testing.expectEqual(@as(usize, 0), try r.reader.stream(&sink.writer, .limited(0)));
    try testing.expectEqual(@as(?Error, null), r.err);
    const got = try r.reader.allocRemaining(gpa, .unlimited);
    defer gpa.free(got);
    try testing.expectEqualStrings("poll", got);
}

test "Reader: a fresh 4 MiB block beside unconsumed bytes fails StreamTooLong" {
    // A valid stream whose serving region cannot hold a fresh block beside
    // one unconsumed byte: a fill that needs the block fails StreamTooLong,
    // but a zero-length poll answers 0 without filling, and consuming the
    // buffered byte lets the block decode.
    const gpa = testing.allocator;
    const block_len = 4 * 1024 * 1024;
    const flen = 7 + 4 + 1 + 4 + block_len + 4;
    const frame_bytes = try gpa.alloc(u8, flen);
    defer gpa.free(frame_bytes);
    var at: usize = 0;
    internal.constant.copyInto("\x04\x22\x4d\x18\x60\x70", frame_bytes[at..][0..6]);
    frame_bytes[6] = frame.headerChecksum(frame_bytes[4..6]);
    at += 7;
    frame.writeBlockHeader(frame_bytes[at..], .uncompressed, 1);
    at += 4;
    frame_bytes[at] = 'A';
    at += 1;
    frame.writeBlockHeader(frame_bytes[at..], .uncompressed, @intCast(block_len));
    at += 4;
    fastmem.set(u8, frame_bytes[at..][0..block_len], 'B');
    at += block_len;
    frame.writeEndMark(frame_bytes[at..]);
    at += 4;
    try testing.expectEqual(flen, at);

    const rbuf = try gpa.create(Buffer);
    defer gpa.destroy(rbuf);
    {
        var in: Io.Reader = .fixed(frame_bytes);
        var r: Reader = .init(&in, rbuf);
        try testing.expectEqualStrings("A", try r.reader.peek(1));
        try testing.expectError(error.ReadFailed, r.reader.peek(2));
        try testing.expectEqual(Error.StreamTooLong, r.err.?);
    }
    {
        const out = try gpa.alloc(u8, 1 + block_len);
        defer gpa.free(out);
        var in: Io.Reader = .fixed(frame_bytes);
        var r: Reader = .init(&in, rbuf);
        try testing.expectEqualStrings("A", try r.reader.peek(1));
        var sink: Io.Writer.Discarding = .init(&.{});
        try testing.expectEqual(@as(usize, 0), try r.reader.stream(&sink.writer, .limited(0)));
        try testing.expectEqual(@as(?Error, null), r.err);
        const got = try r.reader.allocRemaining(gpa, .unlimited);
        defer gpa.free(got);
        try testing.expectEqual(@as(usize, 1 + block_len), got.len);
        try testing.expectEqual(@as(u8, 'A'), got[0]);
        try testing.expectEqual(@as(u8, 'B'), got[1]);
        try testing.expectEqual(@as(u8, 'B'), got[got.len - 1]);
        try testing.expectEqual(@as(?Error, null), r.err);
        try testing.expectEqual(flen, in.seek);
    }
}

test "Reader: the CLI multi-member fixture walks both members" {
    // docs/specs/lz4-frame-format.md, "Frame Concatenation": a flow of
    // concatenated frames decodes to the concatenation of their contents.
    const gpa = testing.allocator;
    const rbuf = try gpa.create(Buffer);
    defer gpa.destroy(rbuf);
    var in: Io.Reader = .fixed(fixtures.frame_multi_member_lz4);
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const n = try streamAll(&in, &out.writer, rbuf);
    try testing.expectEqual(@as(usize, 13 + 14), n);
    try testing.expectEqualStrings("first member\nsecond member\n", out.written());
    try testing.expectEqual(fixtures.frame_multi_member_lz4.len, in.seek);

    // Each CLI fixture also decodes through a Reader to the same bytes as
    // the one-shot decoder.
    var empty_in: Io.Reader = .fixed(fixtures.frame_empty_lz4);
    var empty_out: Io.Writer.Allocating = .init(gpa);
    defer empty_out.deinit();
    try testing.expectEqual(@as(usize, 0), try streamAll(&empty_in, &empty_out.writer, rbuf));
    try testing.expectEqual(fixtures.frame_empty_lz4.len, empty_in.seek);
}
