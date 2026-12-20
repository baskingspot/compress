//! `bzip2.Writer`: a compressing `Io.Writer` that produces one bzip2 stream
//! at any level 1 through 9, driving the same block transforms as the
//! one-shot `encode.compress`.
//!
//! Write the uncompressed bytes through `&w.writer`, then call `finish`. The
//! caller owns the 7,518,052-byte `Writer.Buffer` (`encode.Buffer`), which
//! holds the whole encoder workspace: RLE1 state, the BWT/Huffman scratch,
//! and a 4,096-byte staging region for the embedded `Io.Writer`. Nothing is
//! allocated.
//!
//! Block boundaries are set by the data and the level, never by write
//! chunking: a non-last block is emitted as soon as its RLE1 symbol count
//! reaches `100000 * level - 19` (the reference's RUNNING-mode rule), and a
//! pending RLE1 run carries across the boundary. A `flush` feeds the staged
//! bytes into the encoder and flushes `output`, but never cuts a partial
//! block, so a `Writer` fed the same bytes and finished produces the same
//! stream as the one-shot encode, byte for byte. `finish` is required: it
//! flushes the pending run, emits the last block, writes the end marker,
//! combined CRC, and zero padding, flushes `output`, and poisons the writer.
//!
//! Format: bzip2 has no published specification; the contract is libbzip2
//! 1.0.8 (`docs/specs/README.md` records the absence). API: README.md.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const testing = std.testing;

const fastmem = @import("fastmem");
const fixtures = @import("fixtures");

const internal = @import("../internal/root.zig");
const sentinel = internal.sentinel;
const repeat = @import("../repeat.zig");
const decode = @import("decode.zig");
const encode = @import("encode.zig");
const golden = @import("golden.zig");

/// The caller-owned encoder workspace: the same type and layout as
/// `encode.Buffer` (7,518,052 bytes, the level-9 envelope). Keep it in
/// static or heap storage.
pub const Buffer = encode.Buffer;

const Writer = @This();

/// The `Io.Writer` interface: write the uncompressed bytes through
/// `&w.writer`. Its buffer region is the 4,096-byte staging array inside
/// `Buffer`.
writer: Io.Writer,
/// The sink the compressed stream is written to.
output: *Io.Writer,
/// The caller-owned encoder workspace, in place.
buf: *Buffer,

/// The shared writer machinery (`src/internal/writer.zig`): the generated
/// `Io.Writer` entries and the poisoned `finish`, over this writer's
/// `emitBlock` and `ending`.
const Hooks = internal.writer.VTable(Writer, emitBlock, ending);

/// Start a bzip2 stream into `output`, with `buffer` as the encoder
/// workspace and `options.level` as the stream's level. Write through
/// `&w.writer`, then call `finish`. `init` reads nothing from `output` and
/// allocates nothing.
///
/// Stack: `Buffer` is 7,518,052 bytes and lives in the caller's storage; the
/// writer itself is KiB-scale and is used in place, not moved after `init`.
pub fn init(output: *Io.Writer, buffer: *Buffer, options: encode.Options) Writer {
    encode.driver.init(buffer, options);
    return .{
        .writer = .{
            .buffer = encode.driver.staging(buffer),
            .end = 0,
            .vtable = &Hooks.vtable,
        },
        .output = output,
        .buf = buffer,
    };
}

/// Complete the stream: feed the staged bytes, flush the pending RLE1 run,
/// emit the last block (when any), write the end marker, the combined CRC,
/// and the zero padding, and flush `output`. Without it the stream is
/// incomplete. Terminal: afterwards, and after any failed write to `output`,
/// writes and `finish` return `error.WriteFailed` rather than reporting a
/// truncated stream as complete.
pub fn finish(w: *Writer) Io.Writer.Error!void {
    return Hooks.finish(w);
}

/// Encode all of `in` into `out` through `buffer` at `options.level`, and
/// return the number of input bytes consumed. The stream is finished before
/// returning, so `out` holds the complete compressed stream. Nothing is
/// allocated.
pub fn streamAll(
    in: *Io.Reader,
    out: *Io.Writer,
    buffer: *Buffer,
    options: encode.Options,
) error{ ReadFailed, WriteFailed }!usize {
    var w: Writer = .init(out, buffer, options);
    const n = try in.streamRemaining(&w.writer);
    try w.finish();
    return n;
}

/// Feed one staged region into the encoder, emitting completed blocks. The
/// data-determined rule (`blockDue` before each byte and after the loop)
/// keeps the block boundaries identical to the one-shot encode.
fn feedBytes(w: *Writer, bytes: []const u8) Io.Writer.Error!void {
    for (bytes) |byte| {
        if (encode.driver.blockDue(w.buf)) try emitCompleted(w);
        encode.driver.feedByte(w.buf, byte);
    }
    if (encode.driver.blockDue(w.buf)) try emitCompleted(w);
}

/// Emit a non-last block (the RLE1 pending run stays pending) and advance the
/// block number.
fn emitCompleted(w: *Writer) Io.Writer.Error!void {
    const compressed = encode.driver.emitBlock(w.buf, false);
    try w.output.writeAll(compressed);
    encode.driver.prepareNextBlock(w.buf);
}

/// The generated vtable's `emitBlock`: consume the first `len` staged bytes
/// through the encoder, emitting any completed blocks to `output`, and leave
/// the preserved tail at the front of the staging region (`writer.end -= len`).
fn emitBlock(w: *Writer, len: usize) Io.Writer.Error!void {
    assert(len <= w.writer.end);
    try feedBytes(w, w.writer.buffer[0..len]);
    const keep = w.writer.end - len;
    if (keep > 0 and len > 0) {
        fastmem.move(u8, w.writer.buffer[0..keep], w.writer.buffer[len..][0..keep]);
    }
    w.writer.end = keep;
}

/// The generated vtable's `ending`: flush the pending RLE1 run, emit the last
/// block and footer with zero padding, and write them to `output`. The
/// generated `finish` flushes `output` and poisons the writer afterward.
fn ending(w: *Writer) Io.Writer.Error!void {
    encode.driver.flushRle(w.buf);
    const compressed = encode.driver.emitBlock(w.buf, true);
    try w.output.writeAll(compressed);
}

// ---------------------------------------------------------------------------
// Tests. Spec: C:compress.c (block/stream emission), C:bzlib.c (RLE1 and
// block framing), `src/internal/writer.zig` (lifecycle and flush policy).
// Every pinned stream is libbzip2 1.0.8 output; chunked feeds must equal the
// one-shot bytes because block boundaries are data-determined.
// ---------------------------------------------------------------------------

/// The shared test workspace: 7.5 MiB, too large for a test stack.
var test_buffer: Buffer = undefined;

/// Write `plain` once through a fresh Writer and expect exactly `want`.
fn expectWriter(level: encode.Level, plain: []const u8, want: []const u8) !void {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var w: Writer = .init(&out.writer, &test_buffer, .{ .level = level });
    try w.writer.writeAll(plain);
    try w.finish();
    try testing.expectEqualSlices(u8, want, out.written());
}

/// The one-shot encode's bytes in a caller-owned allocation.
const OneShot = struct {
    storage: []u8,
    len: usize,

    fn bytes(self: OneShot) []const u8 {
        return self.storage[0..self.len];
    }

    fn deinit(self: OneShot) void {
        testing.allocator.free(self.storage);
    }
};

/// Encode `plain` with the one-shot, for comparing against a streaming
/// output.
fn oneShot(plain: []const u8, level: encode.Level) !OneShot {
    const target = try testing.allocator.alloc(
        u8,
        encode.maxCompressedLength(plain.len),
    );
    errdefer testing.allocator.free(target);
    const n = try encode.compressBuffered(plain, target, &test_buffer, .{ .level = level });
    return .{ .storage = target, .len = n };
}

test "Writer: the buffer alias and every published stream pin" {
    // Writer.Buffer is encode.Buffer, the pinned 7,518,052-byte envelope.
    try testing.expectEqual(@as(usize, 7_518_052), @sizeOf(Writer.Buffer));
    try testing.expectEqual(@as(usize, 7_518_052), @sizeOf(Buffer));

    // Empty stream at every level: 14 bytes, header through combined CRC.
    for (golden.empty_streams, 0..) |want, i| {
        var out: Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        const level: encode.Level = @fromBackingInt(@as(u8, @intCast(i + 1)));
        var w: Writer = .init(&out.writer, &test_buffer, .{ .level = level });
        try w.finish();
        try testing.expectEqualSlices(u8, &want, out.written());
    }

    // Fed-once Writer bytes equal libbzip2 1.0.8 at levels 1 and 9.
    try expectWriter(.@"9", "hello world\n", &golden.go_hello_world);
    try expectWriter(.@"1", "hello world\n", &golden.encode_hello_level1);
    try expectWriter(.@"9", "Hello, world!", &golden.hello_world);
    try expectWriter(.@"1", "aaaa", &golden.encode_a4_level1);
    try expectWriter(.@"1", repeat.repeatString("a", 259), &golden.encode_a259_level1);
    try expectWriter(.@"9", repeat.repeatString("a", 255), &golden.encode_a255_level9);
    try expectWriter(.@"9", repeat.repeatString("a", 256), &golden.encode_a256_level9);
    try expectWriter(.@"1", repeat.repeatString("abba", 2501), &golden.encode_abba_level1);

    const multi = repeat.repeatString("abcdefghij", 12_000);
    try expectWriter(.@"1", multi, &golden.two_block_level1);

    const ab_plain = try testing.allocator.alloc(u8, 120_000);
    defer testing.allocator.free(ab_plain);
    for (ab_plain, 0..) |*byte, i| byte.* = if ((i & 1) == 0) 'a' else 'b';
    try expectWriter(.@"1", ab_plain, &golden.encode_ab_level1);
    try expectWriter(.@"9", ab_plain, &golden.encode_ab_level9);

    // The libbzip2 sample recompress: 120,244 bytes, level 3, well past the
    // staging region so the Writer drains many times.
    try expectWriter(.@"3", fixtures.sample3_ref, fixtures.sample3_bz2);
}

test "Writer: chunked writes and flushes equal the one-shot stream" {
    // Block boundaries depend only on the input bytes and level, never on
    // write chunking or on flush calls. Feed a 20 KB text and the periodic
    // 120,000-byte level-1 shape in uneven chunks with periodic flushes, and
    // require the one-shot bytes.
    const text = try testing.allocator.alloc(u8, 20_000);
    defer testing.allocator.free(text);
    const phrase = "the quick brown fox jumps over the lazy dog. ";
    for (text, 0..) |*byte, i| byte.* = phrase[i % phrase.len];
    const expected_text = try oneShot(text, .@"9");
    defer expected_text.deinit();
    {
        var out: Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var w: Writer = .init(&out.writer, &test_buffer, .{ .level = .@"9" });
        var pos: usize = 0;
        const chunks = [_]usize{ 1, 7, 4096, 13, 1000, 3, 64 };
        var k: usize = 0;
        while (pos < text.len) {
            const take = @min(chunks[k % chunks.len], text.len - pos);
            try w.writer.writeAll(text[pos..][0..take]);
            pos += take;
            k += 1;
            if (k % 3 == 0) try w.writer.flush();
        }
        try w.finish();
        try testing.expectEqualSlices(u8, expected_text.bytes(), out.written());
    }

    const multi = repeat.repeatString("abcdefghij", 12_000);
    const expected_multi = try oneShot(multi, .@"1");
    defer expected_multi.deinit();
    {
        var out: Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var w: Writer = .init(&out.writer, &test_buffer, .{ .level = .@"1" });
        var pos: usize = 0;
        while (pos < multi.len) {
            const take = @min(137, multi.len - pos);
            try w.writer.writeAll(multi[pos..][0..take]);
            pos += take;
            try w.writer.flush();
        }
        try w.finish();
        try testing.expectEqualSlices(u8, &golden.two_block_level1, out.written());
        try testing.expectEqualSlices(u8, expected_multi.bytes(), out.written());
    }
}

test "Writer: flush never cuts a partial block" {
    // A flush feeds the staged bytes into the encoder and flushes `output`,
    // but a partial block stays pending: the output is empty until the block
    // completes or `finish` runs.
    {
        var out: Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var w: Writer = .init(&out.writer, &test_buffer, .{ .level = .@"9" });
        try w.writer.writeAll("hello world\n");
        try w.writer.flush();
        try testing.expectEqual(@as(usize, 0), out.written().len);
        try w.finish();
        try testing.expectEqualSlices(u8, &golden.go_hello_world, out.written());
    }
    {
        // A level-1 stream's first block is 99,981 symbols; 10,000 bytes of
        // the two-block shape are far below it, so flushing emits nothing.
        const multi = repeat.repeatString("abcdefghij", 12_000);
        var out: Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var w: Writer = .init(&out.writer, &test_buffer, .{ .level = .@"1" });
        try w.writer.writeAll(multi[0..10_000]);
        try w.writer.flush();
        try testing.expectEqual(@as(usize, 0), out.written().len);
        try w.writer.writeAll(multi[10_000..]);
        try w.finish();
        try testing.expectEqualSlices(u8, &golden.two_block_level1, out.written());
    }
}

test "Writer: writableSliceGreedy rebases by emitting, never dropping" {
    // A consumer writing through `writableSliceGreedy` + `advance` lands on
    // `rebase` when the staging region is full. `emitBlock` must feed the
    // staged bytes into the encoder rather than discard them.
    const gpa = testing.allocator;
    const first = try gpa.alloc(u8, encode.staging_len);
    defer gpa.free(first);
    fastmem.set(u8, first, 'a');
    const second = try gpa.alloc(u8, encode.staging_len);
    defer gpa.free(second);
    fastmem.set(u8, second, 'b');

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var w: Writer = .init(&out.writer, &test_buffer, .{ .level = .@"9" });
    try w.writer.writeAll(first);
    const dest = try w.writer.writableSliceGreedy(1);
    try testing.expectEqual(@as(usize, encode.staging_len), dest.len);
    fastmem.set(u8, dest, 'b');
    w.writer.advance(dest.len);
    try w.writer.writeAll("ccc");
    try w.finish();

    const plain_len = 2 * encode.staging_len + 3;
    const target = try gpa.alloc(u8, plain_len + 32);
    defer gpa.free(target);
    sentinel.fill(target);
    const n = try decode.decompress(out.written(), target[0..plain_len]);
    try testing.expectEqual(plain_len, n);
    try testing.expectEqualSlices(u8, first, target[0..encode.staging_len]);
    try testing.expectEqualSlices(u8, second, target[encode.staging_len..][0..encode.staging_len]);
    try testing.expectEqualStrings("ccc", target[2 * encode.staging_len ..][0..3]);
    try sentinel.expect(target, n);
}

test "Writer: finish is required and poisons after success or failure" {
    // Success: after finish, further writes and a second finish return
    // error.WriteFailed.
    {
        var out: Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var w: Writer = .init(&out.writer, &test_buffer, .{});
        try w.writer.writeAll("hello world\n");
        try w.finish();
        try testing.expectEqualSlices(u8, &golden.go_hello_world, out.written());
        try testing.expectError(error.WriteFailed, w.writer.writeAll("more"));
        try testing.expectError(error.WriteFailed, w.finish());
    }
    // A failing sink during finish poisons the writer too, never returning a
    // false success on a truncated stream.
    {
        var small: [1]u8 = undefined;
        var sink: Io.Writer = .fixed(&small);
        var w: Writer = .init(&sink, &test_buffer, .{});
        try w.writer.writeAll("hello world\n");
        try testing.expectError(error.WriteFailed, w.finish());
        try testing.expectError(error.WriteFailed, w.writer.writeAll("more"));
        try testing.expectError(error.WriteFailed, w.finish());
    }
}

test "Writer: streamAll pumps one stream and returns the input count" {
    // The one-call pump finishes the stream and returns the consumed input.
    {
        const plain = "hello world\n";
        var out: Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var in: Io.Reader = .fixed(plain);
        const served = try Writer.streamAll(&in, &out.writer, &test_buffer, .{ .level = .@"1" });
        try testing.expectEqual(plain.len, served);
        try testing.expectEqualSlices(u8, &golden.encode_hello_level1, out.written());
    }
    // Empty input produces the level-9 empty stream, zero bytes served.
    {
        var out: Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var in: Io.Reader = .fixed("");
        const served = try Writer.streamAll(&in, &out.writer, &test_buffer, .{});
        try testing.expectEqual(@as(usize, 0), served);
        try testing.expectEqualSlices(u8, &golden.empty_streams[8], out.written());
    }
    // The multi-block shape through the pump.
    {
        const multi = repeat.repeatString("abcdefghij", 12_000);
        var out: Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var in: Io.Reader = .fixed(multi);
        const served = try Writer.streamAll(&in, &out.writer, &test_buffer, .{ .level = .@"1" });
        try testing.expectEqual(multi.len, served);
        try testing.expectEqualSlices(u8, &golden.two_block_level1, out.written());
    }
}
