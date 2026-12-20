//! lz4.Writer: a compressing `Io.Writer` that produces one LZ4 frame.
//!
//! `init` wraps the output `Io.Writer` and a caller-provided `Buffer`; write
//! through `&w.writer` and end the frame with `finish`. The header is written
//! lazily before the first output byte; the content size is never declared
//! (the streaming length is unknown). Blocks are split at `options.block_size`
//! whatever the caller's write sizes were, and a block that does not compress
//! strictly smaller than its source is stored uncompressed, matching liblz4.
//! `finish` writes the EndMark and the optional content checksum; it is
//! required and terminal, and a failed or finished writer returns
//! `error.WriteFailed` forever.
//!
//! The `Io.Writer` entry points, lazy header, block emission slide, and the
//! poisoned `finish` are the shared writer machinery's
//! (`src/internal/writer.zig`); this file supplies the frame framing and the
//! encoder state in the caller's `Buffer`.
//!
//! Format: docs/specs/lz4-frame-format.md, "General Structure of LZ4 Frame
//! format", "Frame Descriptor", "Data Blocks".

const std = @import("std");
const print = std.debug.print;
const Io = std.Io;
const testing = std.testing;

const fastmem = @import("fastmem");

const internal = @import("../internal/root.zig");
const sentinel = internal.sentinel;
const block_encode = @import("block_encode.zig");
const common = @import("common.zig");
const writeInt = common.writeInt;
const decode = @import("decode.zig");
const encode = @import("encode.zig");
const frame = @import("frame.zig");
const max_block_size = frame.max_frame_block_size;
const source_view = @import("source.zig");
/// The linked-block history length, the format's match window.
const history_size = source_view.window_size;
const xxh32 = @import("xxh32.zig");

/// The caller-provided buffer: 4 MiB of block assembly, 4 MiB of compressed
/// block staging, 64 KiB of linked history, and the encoder scratch
/// (`block_encode.EncodeState`). About 8.3 MiB; keep it in static or heap
/// storage, not on the stack.
pub const Buffer = struct {
    block: [max_block_size]u8,
    compressed: [max_block_size]u8,
    history: [history_size]u8,
    state: block_encode.EncodeState,
};

/// The `Io.Writer` interface: write through `&w.writer`.
writer: Io.Writer,
/// Where the frame goes.
output: *Io.Writer,
/// The caller-provided working space.
buffer: *Buffer,
/// The options fixed for this frame's lifetime.
options: encode.Options,
/// Whether the frame header has reached `output`.
header: enum { pending, written },
/// The content checksum state (XXH32, seed 0) folded as blocks are emitted.
content_checksum: xxh32.State,
/// Bytes of linked history kept in `buffer.history` (0..history_len).
history_len: usize,

const Writer = @This();

const Hooks = internal.writer.VTable(Writer, emitBlock, ending);

/// Create a writer that compresses to `output` as one LZ4 frame, using
/// `buffer` as its working space. `options` is fixed for the frame. Write
/// through `&w.writer` and end the frame with `finish`.
///
/// `init` writes nothing to `output`: the header is emitted lazily by the
/// first call that can emit a byte. Do not move the writer once you have
/// started using it.
pub fn init(output: *Io.Writer, buffer: *Buffer, options: encode.Options) Writer {
    var w: Writer = undefined;
    initInPlace(&w, output, buffer, options);
    return w;
}

/// Start a frame in `w` in place, as `init` does. The writer's own state is
/// small; `buffer` holds the large scratch.
pub fn initInPlace(w: *Writer, output: *Io.Writer, buffer: *Buffer, options: encode.Options) void {
    w.* = .{
        .writer = .{
            .buffer = buffer.block[0..options.block_size.bytes()],
            .end = 0,
            .vtable = &Hooks.vtable,
        },
        .output = output,
        .buffer = buffer,
        .options = options,
        .header = .pending,
        .content_checksum = xxh32.State.init(0),
        .history_len = 0,
    };
}

/// End the frame: write the header if nothing has been written yet, emit the
/// buffered block, write the EndMark and the optional content checksum, and
/// flush `output`. Call it once; without it the output is not a complete
/// frame. After `finish`, and after any failed write, every call on the
/// writer returns `error.WriteFailed`, so a truncated frame is never reported
/// as a success.
pub fn finish(w: *Writer) Io.Writer.Error!void {
    return Hooks.finish(w);
}

/// Compress everything `in` yields into one LZ4 frame in `out` using `buffer`,
/// and return the number of input bytes consumed. `in` is read to its end and
/// the frame is finished and flushed before the call returns. Returns
/// `error.ReadFailed` for an input failure and `error.WriteFailed` for an
/// output failure. Does not allocate; the large scratch is the caller's
/// `buffer`.
pub fn streamAll(
    in: *Io.Reader,
    out: *Io.Writer,
    buffer: *Buffer,
    options: encode.Options,
) Io.Reader.StreamRemainingError!usize {
    var w: Writer = undefined;
    initInPlace(&w, out, buffer, options);
    const n = try in.streamRemaining(&w.writer);
    try finish(&w);
    return n;
}

fn blockSizeId(block_size: encode.BlockSize) u8 {
    return switch (block_size) {
        .@"64KB" => 4,
        .@"256KB" => 5,
        .@"1MB" => 6,
        .@"4MB" => 7,
    };
}

/// Emit the frame header once, before any other output byte.
fn ensureHeader(w: *Writer) Io.Writer.Error!void {
    if (w.header == .written) return;
    const header: frame.Header = .{
        .block_independent = !w.options.linked_blocks,
        .block_checksum = w.options.block_checksum,
        .content_size = null,
        .content_checksum = w.options.content_checksum,
        .dict_id = null,
        .block_size_id = blockSizeId(w.options.block_size),
        .block_max_size = w.options.block_size.bytes(),
    };
    var bytes: [frame.max_header_len]u8 = undefined;
    const len = frame.writeHeader(&bytes, header);
    try w.output.writeAll(bytes[0..len]);
    w.header = .written;
}

/// Encode and emit the first `len` bytes of the block region as one frame
/// data block, leaving any remaining bytes at the front (the shared writer
/// machinery's emitBlock contract).
fn emitBlock(w: *Writer, len: usize) Io.Writer.Error!void {
    try ensureHeader(w);
    const old_end = w.writer.end;
    if (len > 0) try emitDataBlock(w, w.writer.buffer[0..len]);
    const tail = old_end - len;
    if (tail > 0) {
        fastmem.move(u8, w.writer.buffer[0..tail], w.writer.buffer[len..old_end]);
    }
    w.writer.end = tail;
}

/// Compress and write one data block: a block that does not shrink is stored
/// uncompressed. Updates the content checksum and linked history over the
/// original input bytes.
fn emitDataBlock(w: *Writer, block: []const u8) Io.Writer.Error!void {
    const params = block_encode.paramsForLevel(@backingInt(w.options.level));
    const history = if (w.options.linked_blocks)
        w.buffer.history[0..w.history_len]
    else
        &[_]u8{};

    var compressed_len: usize = 0;
    var is_compressed = false;
    if (block.len > 1) {
        const cap = block.len - 1;
        const scratch = w.buffer.compressed[0..cap];
        if (block_encode.compressBlock(block, scratch, history, params, &w.buffer.state)) |n| {
            if (n < block.len) {
                compressed_len = n;
                is_compressed = true;
            }
        } else |err| switch (err) {
            error.BufferTooSmall => {},
        }
    }
    const stored: []const u8 = if (is_compressed)
        w.buffer.compressed[0..compressed_len]
    else
        block;

    var header_bytes: [4]u8 = undefined;
    frame.writeBlockHeader(
        &header_bytes,
        if (is_compressed) .compressed else .uncompressed,
        @intCast(stored.len),
    );
    try w.output.writeAll(&header_bytes);
    try w.output.writeAll(stored);
    if (w.options.block_checksum) {
        var crc_bytes: [4]u8 = undefined;
        writeInt(u32, &crc_bytes, frame.blockChecksum(stored));
        try w.output.writeAll(&crc_bytes);
    }
    if (w.options.content_checksum) w.content_checksum.update(block);
    if (w.options.linked_blocks) {
        source_view.updateHistory(&w.buffer.history, &w.history_len, block);
    }
}

/// Write the frame footer after the last block: EndMark and the optional
/// content checksum.
fn ending(w: *Writer) Io.Writer.Error!void {
    try ensureHeader(w);
    var footer_bytes: [8]u8 = undefined;
    frame.writeEndMark(&footer_bytes);
    var len: usize = 4;
    if (w.options.content_checksum) {
        writeInt(u32, footer_bytes[4..8], w.content_checksum.final());
        len = 8;
    }
    try w.output.writeAll(footer_bytes[0..len]);
}

// ---------------------------------------------------------------------------
// Tests. Spec: docs/specs/lz4-frame-format.md. Every decode is sentinel-checked.
// ---------------------------------------------------------------------------

/// Decode `frame_bytes` with the one-shot decoder and expect `want`, leaving
/// the sentinel past the decoded length untouched.
fn decodeWritten(frame_bytes: []const u8, want: []const u8) !void {
    const gpa = testing.allocator;
    const out = try gpa.alloc(u8, want.len + @as(usize, sentinel.len));
    defer gpa.free(out);
    sentinel.fill(out);
    const n = try decode.decompress(frame_bytes, out[0..want.len]);
    try testing.expectEqual(want.len, n);
    try testing.expectEqualSlices(u8, want, out[0..n]);
    try sentinel.expect(out, n);
}

/// Encode `source` through a `Writer` with `options`, decode with the
/// one-shot decoder, and expect identity with the sentinel rule.
fn roundTrip(source: []const u8, options: encode.Options) !void {
    const gpa = testing.allocator;
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const buffer = try gpa.create(Buffer);
    defer gpa.destroy(buffer);
    var w: Writer = .init(&out.writer, buffer, options);
    try w.writer.writeAll(source);
    try w.finish();
    try decodeWritten(out.written(), source);
}

test "Writer: the buffer type pins its size" {
    // 4 MiB assembly + 4 MiB compressed staging + 64 KiB history + HC state
    // (the larger union variant, 262,152 bytes).
    try testing.expectEqual(@as(usize, 8_781_880), @sizeOf(Buffer));
}

test "Writer: the header is lazy and written before the first byte" {
    // docs/specs/lz4-frame-format.md, "Frame Descriptor": the header is
    // emitted by the first call that can emit a byte; Writer never declares a
    // content size.
    const gpa = testing.allocator;
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const buffer = try gpa.create(Buffer);
    defer gpa.destroy(buffer);
    var w: Writer = .init(&out.writer, buffer, .{});
    try testing.expectEqual(@as(usize, 0), out.written().len);

    try w.writer.flush();
    try testing.expectEqual(@as(usize, frame.min_header_len), out.written().len);
    const header = try frame.parseHeader(out.written());
    try testing.expectEqual(@as(?u64, null), header.content_size);
    try testing.expect(header.content_checksum);
    try testing.expect(header.block_independent);

    try w.writer.writeAll("x");
    try testing.expectEqual(@as(usize, frame.min_header_len), out.written().len);
    try w.writer.flush();
    try testing.expect(out.written().len > frame.min_header_len);
    try w.writer.writeAll("y");
    try w.finish();
    try decodeWritten(out.written(), "xy");
}

test "Writer: the frame matches the one-shot encoder with matching options" {
    // The one-shot encoder omits the content size with store_content_size
    // false and writes the same blocks as the streaming writer when the block
    // size is not reduced.
    const gpa = testing.allocator;
    const phrase = "the quick brown fox jumps over the lazy dog. ";
    const lengths = [_]usize{ 0, 5, 70_000 };
    const levels = [_]encode.Level{ .@"1", .@"2", .@"9", .@"12" };
    const buffer = try gpa.create(Buffer);
    defer gpa.destroy(buffer);
    for (lengths) |len| {
        const source = try gpa.alloc(u8, len);
        defer gpa.free(source);
        for (source, 0..) |*byte, i| byte.* = phrase[i % phrase.len];
        for (levels) |level| {
            const options: encode.Options = .{
                .level = level,
                .store_content_size = false,
                .block_checksum = true,
            };
            var streamed: Io.Writer.Allocating = .init(gpa);
            defer streamed.deinit();
            var w: Writer = .init(&streamed.writer, buffer, options);
            try w.writer.writeAll(source);
            try w.finish();
            const one_shot = try gpa.alloc(u8, encode.maxCompressedLength(len));
            defer gpa.free(one_shot);
            const one_len = try encode.compress(source, one_shot, options);
            try testing.expectEqualSlices(u8, one_shot[0..one_len], streamed.written());
            try decodeWritten(streamed.written(), source);
        }
    }
}

test "Writer: linked blocks match the one-shot linked frame" {
    // docs/specs/lz4-frame-format.md, "Frame Descriptor — Block Independence
    // flag": linked blocks carry the last 64 KiB of input into the next block.
    const gpa = testing.allocator;
    const phrase = "the quick brown fox jumps over the lazy dog. ";
    const len = 70_000;
    const source = try gpa.alloc(u8, len);
    defer gpa.free(source);
    for (source, 0..) |*byte, i| byte.* = phrase[i % phrase.len];
    const options: encode.Options = .{ .linked_blocks = true, .store_content_size = false };
    const buffer = try gpa.create(Buffer);
    defer gpa.destroy(buffer);
    var streamed: Io.Writer.Allocating = .init(gpa);
    defer streamed.deinit();
    var w: Writer = .init(&streamed.writer, buffer, options);
    try w.writer.writeAll(source);
    try w.finish();

    const one_shot = try gpa.alloc(u8, encode.maxCompressedLength(len));
    defer gpa.free(one_shot);
    const one_len = try encode.compress(source, one_shot, options);
    try testing.expectEqualSlices(u8, one_shot[0..one_len], streamed.written());
    try decodeWritten(streamed.written(), source);
}

test "Writer: round-trips across block boundaries and levels" {
    const gpa = testing.allocator;
    const lengths = [_]usize{ 0, 1, 12, 64 * 1024 - 1, 64 * 1024, 64 * 1024 + 1, 200_000 };
    for (lengths) |len| {
        const source = try gpa.alloc(u8, len);
        defer gpa.free(source);
        for (source, 0..) |*byte, i| byte.* = @truncate(i *% 31 +% i / 97);
        for ([_]encode.Level{ .@"1", .@"9" }) |level| {
            try roundTrip(source, .{ .level = level, .block_checksum = true });
        }
    }
}

test "Writer: the writableSliceGreedy path round-trips" {
    // The consumer writes directly into the block region through
    // `writableSliceGreedy` + `advance`; a full region lands on `rebase`,
    // which must emit the front and slide the preserved tail, never drop it.
    const gpa = testing.allocator;
    const buffer = try gpa.create(Buffer);
    defer gpa.destroy(buffer);
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var w: Writer = .init(&out.writer, buffer, .{ .block_size = .@"64KB" });

    const block_len = 64 * 1024;
    const total = 2 * block_len + 1234;
    const expect = try gpa.alloc(u8, total);
    defer gpa.free(expect);
    var written: usize = 0;
    var fill: u8 = 0;
    while (written < total) : (fill +%= 1) {
        const mark = fill;
        const chunk = @min(block_len, total - written);
        fastmem.set(u8, expect[written..][0..chunk], mark);
        var chunk_written: usize = 0;
        while (chunk_written < chunk) {
            const dest = try w.writer.writableSliceGreedy(1);
            const n = @min(dest.len, chunk - chunk_written);
            fastmem.set(u8, dest[0..n], mark);
            w.writer.advance(n);
            chunk_written += n;
        }
        written += chunk;
    }
    try w.finish();
    try decodeWritten(out.written(), expect);
}

test "Writer: random write machinery sequences stay correct" {
    const gpa = testing.allocator;
    var rng = std.Random.DefaultPrng.init(99);
    const rand = rng.random();
    const buffer = try gpa.create(Buffer);
    defer gpa.destroy(buffer);
    var iter: usize = 0;
    while (iter < 16) : (iter += 1) {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var expect: std.ArrayList(u8) = .empty;
        defer expect.deinit(gpa);
        var w: Writer = .init(&out.writer, buffer, .{ .block_size = .@"64KB" });
        var ops: usize = 0;
        while (ops < 8) : (ops += 1) {
            var a: [3000]u8 = undefined;
            var b: [5000]u8 = undefined;
            var pattern: [7]u8 = undefined;
            rand.bytes(&a);
            rand.bytes(&b);
            rand.bytes(&pattern);
            const a_len = rand.uintAtMost(usize, a.len);
            const b_len = rand.uintAtMost(usize, b.len);
            const p_len = rand.intRangeAtMost(usize, 1, pattern.len);
            const splat = rand.uintAtMost(usize, 3000);
            switch (rand.uintLessThan(u8, 5)) {
                0 => {
                    var data = [_][]const u8{ a[0..a_len], b[0..b_len], pattern[0..p_len] };
                    try w.writer.writeSplatAll(&data, splat);
                    try expect.appendSlice(gpa, a[0..a_len]);
                    try expect.appendSlice(gpa, b[0..b_len]);
                    for (0..splat) |_| try expect.appendSlice(gpa, pattern[0..p_len]);
                },
                1 => {
                    var data = [_][]const u8{ a[0..a_len], b[0..b_len] };
                    try w.writer.writeVecAll(&data);
                    try expect.appendSlice(gpa, a[0..a_len]);
                    try expect.appendSlice(gpa, b[0..b_len]);
                },
                2 => {
                    try w.writer.splatBytesAll(pattern[0..p_len], splat);
                    for (0..splat) |_| try expect.appendSlice(gpa, pattern[0..p_len]);
                },
                3 => {
                    const dest = try w.writer.writableSliceGreedy(1);
                    const n = @min(dest.len, b_len);
                    fastmem.copy(u8, dest[0..n], b[0..n]);
                    w.writer.advance(n);
                    try expect.appendSlice(gpa, b[0..n]);
                },
                else => {
                    try w.writer.writeByte(pattern[0]);
                    try expect.append(gpa, pattern[0]);
                    if (rand.boolean()) try w.writer.flush();
                },
            }
        }
        try w.finish();
        decodeWritten(out.written(), expect.items) catch |err| {
            print("\nFAIL: iter {d}: {s}\n", .{ iter, @errorName(err) });
            return err;
        };
    }
}

test "Writer: a failed or finished writer never reports a false success" {
    const gpa = testing.allocator;
    const buffer = try gpa.create(Buffer);
    defer gpa.destroy(buffer);
    var small: [16]u8 = undefined;
    var fixed_out: Io.Writer = .fixed(&small);
    var w: Writer = .init(&fixed_out, buffer, .{});
    try w.writer.writeAll("a block that overflows the fixed output");
    try testing.expectError(error.WriteFailed, w.finish());
    try testing.expectError(error.WriteFailed, w.finish());

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var w2: Writer = .init(&out.writer, buffer, .{});
    try w2.writer.writeAll("hello, lz4");
    try w2.finish();
    try testing.expectError(error.WriteFailed, w2.writer.writeAll("more"));
    try testing.expectError(error.WriteFailed, w2.finish());
}

test "Writer: streamAll consumes its input exactly and writes one frame" {
    const gpa = testing.allocator;
    const buffer = try gpa.create(Buffer);
    defer gpa.destroy(buffer);
    const phrase = "the quick brown fox jumps over the lazy dog. ";
    const source = try gpa.alloc(u8, 100_000);
    defer gpa.free(source);
    for (source, 0..) |*byte, i| byte.* = phrase[i % phrase.len];
    var in: Io.Reader = .fixed(source);
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try testing.expectEqual(
        source.len,
        try Writer.streamAll(&in, &out.writer, buffer, .{}),
    );
    try testing.expectEqual(source.len, in.seek);
    try decodeWritten(out.written(), source);

    var empty_in: Io.Reader = .fixed("");
    var empty_out: Io.Writer.Allocating = .init(gpa);
    defer empty_out.deinit();
    try testing.expectEqual(
        @as(usize, 0),
        try Writer.streamAll(&empty_in, &empty_out.writer, buffer, .{}),
    );
    try decodeWritten(empty_out.written(), "");
}
