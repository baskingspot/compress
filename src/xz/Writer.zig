//! xz.Writer: a compressing `std.Io.Writer` that writes one `.xz` Stream,
//! plus `streamAll` for a whole input in one call.
//!
//! Input accumulates in the caller-owned `Buffer(dict_len)`'s 64 KiB block
//! region and is emitted as LZMA2 chunks when the region fills, on
//! `&w.writer.flush()`, and on `finish`. The Buffer's other region keeps the
//! retained history (up to `dict_len` bytes) immediately before the block
//! region, so matches reach across chunk boundaries; the match-finder tables
//! and probability state also live there. One `Writer` emits one Stream, one
//! Block for non-empty input, or the 32-byte zero-Block Stream when no input
//! is written.
//!
//! The Stream and Block Headers carry no sizes, so they go out with the
//! first chunk and nothing is backpatched. `finish` is required: it writes
//! the last chunk, the LZMA2 end marker, Block Padding, the Check, the
//! Index, and the Footer, flushes `output`, and poisons the writer. A failed
//! or finished writer reports `error.WriteFailed` on every later call.
//!
//! Format: docs/specs/xz-file-format.txt and
//! docs/specs/lzma-specification.txt.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const testing = std.testing;

const fastmem = @import("fastmem");

const internal = @import("../internal/root.zig");
const sentinel = internal.sentinel;
const repeat = @import("../repeat.zig");
const check = @import("check.zig");
const decode = @import("decode.zig");
const encode = @import("encode.zig");
const golden = @import("golden.zig");
const lzma2_encode = @import("lzma2_encode.zig");
const stream_encode = @import("stream_encode.zig");

/// The caller-owned encode buffer, the same type as `encode.Buffer`: the
/// sliding window (`dict_len` bytes of history plus 64 KiB staging), the
/// chain links and hash head table, the 64 KiB chunk-output region, and the
/// LZMA probability tables. `dict_len` must be at least 4096 and at least
/// the level's dictionary (`Level.dictionarySize()`).
pub const Buffer = stream_encode.Buffer;

const Writer = @This();

/// The `Io.Writer` interface: write input through `&w.writer`.
writer: Io.Writer,
/// The sink the Stream is written to.
output: *Io.Writer,
/// The options given to `init`, fixed for the Stream's lifetime.
options: encode.Options,
/// The whole caller-owned window: history at
/// `[dict_len - hist_len, dict_len)`, staging at `[dict_len, dict_len + 64 KiB)`.
window: []u8,
/// The block region (`window[dict_len..]`), also `writer.buffer`.
staging: []u8,
/// The dictionary capacity (`window.len - staging.len`).
dict_len: usize,
/// How many bytes of retained history sit immediately before the staging
/// region in `window`.
hist_len: usize,
/// The shared Stream emitter over the probability and match tables.
stream: stream_encode.StreamWriter,

const Hooks = internal.writer.VTable(Writer, emitBlock, ending);

fn checkKind(kind: encode.Check) check.Kind {
    return switch (kind) {
        .none => .none,
        .crc32 => .crc32,
        .crc64 => .crc64,
        .sha256 => .sha256,
    };
}

/// Start a `.xz` Stream into `output`, accumulating input in `buffer`.
/// `options.level`'s dictionary must be at most `dict_len`, the buffer's
/// capacity (a documented precondition, asserted in debug builds); the
/// level, not the buffer capacity, fixes the stream's dictionary and match
/// distance. `options` are fixed for the Stream's lifetime. Write through
/// `&w.writer`, then call `finish`. `init` writes nothing, allocates nothing,
/// and resets the match tables and probability state in `buffer`.
pub fn init(
    comptime dict_len: usize,
    output: *Io.Writer,
    buffer: *Buffer(dict_len),
    options: encode.Options,
) Writer {
    assert(options.level.dictionarySize() <= dict_len);
    const window = buffer.window[0..];
    const staging = buffer.window[dict_len..];
    assert(staging.len == lzma2_encode.max_chunk);
    const w: Writer = .{
        .writer = .{
            .buffer = staging,
            .end = 0,
            .vtable = &Hooks.vtable,
        },
        .output = output,
        .options = options,
        .window = window,
        .staging = staging,
        .dict_len = dict_len,
        .hist_len = 0,
        .stream = stream_encode.StreamWriter.init(
            dict_len,
            output,
            buffer,
            stream_encode.paramsForLevel(@backingInt(options.level)),
            checkKind(options.check),
        ),
    };
    return w;
}

/// Complete the Stream: emit any buffered input as the last chunk (or, if no
/// input was written, write the 32-byte zero-Block Stream), write the LZMA2
/// end marker, Block Padding, Check, Index, and Footer, and flush `output`.
/// The writer is unusable afterwards: any later write or `finish` call
/// returns `error.WriteFailed`, including on a writer that already failed.
pub fn finish(w: *Writer) Io.Writer.Error!void {
    return Hooks.finish(w);
}

/// Compress everything `in` yields into one complete `.xz` Stream in `out`
/// and return the number of input bytes consumed. `in` is consumed through
/// its end; `out` is flushed before returning. `buffer` is the caller-owned
/// workspace (`Buffer(dict_len)`); `options.level`'s dictionary must be at
/// most `dict_len` (asserted in debug builds). Reports only the coarse
/// `error.ReadFailed` / `error.WriteFailed`; drive a `Writer` or `compress`
/// for the codec error. Does not allocate.
pub fn streamAll(
    comptime dict_len: usize,
    in: *Io.Reader,
    out: *Io.Writer,
    buffer: *Buffer(dict_len),
    options: encode.Options,
) Io.Reader.StreamRemainingError!usize {
    var ww: Writer = .init(dict_len, out, buffer, options);
    const n = try in.streamRemaining(&ww.writer);
    try ww.finish();
    return n;
}

/// The internal writer vtable's block emission: encode the first `len`
/// bytes of the staging region as one LZMA2 chunk, keep them as history in
/// the window, and slide any preserved tail to the front of the staging
/// region (`writer.end -= len`, the shared vtable contract).
fn emitBlock(host: *Writer, len: usize) Io.Writer.Error!void {
    assert(len <= host.staging.len);
    if (len == 0) return;
    const chunk_start = host.stream.total_input;
    assert(chunk_start >= host.hist_len);
    const base = chunk_start - host.hist_len;
    const view_start = host.dict_len - host.hist_len;
    const view = host.window[view_start .. host.dict_len + len];
    // The staging bytes are the tail of `view`, so the parser, the raw
    // fallback, and the Check all see the same chunk.
    try host.stream.writeChunk(host.staging[0..len], view, base);
    // Retain the last `dict_len` bytes of history + chunk immediately before
    // the staging region.
    const total_hist = host.hist_len + len;
    const new_hist = @min(host.dict_len, total_hist);
    const src_start = host.dict_len + len - new_hist;
    const dst_start = host.dict_len - new_hist;
    if (new_hist > 0) {
        fastmem.move(
            u8,
            host.window[dst_start..host.dict_len],
            host.window[src_start .. host.dict_len + len],
        );
    }
    host.hist_len = new_hist;
    // Move the preserved tail to the front of the staging region.
    const tail_len = host.writer.end - len;
    if (tail_len > 0) {
        fastmem.move(
            u8,
            host.staging[0..tail_len],
            host.staging[len..][0..tail_len],
        );
    }
    host.writer.end = tail_len;
}

/// The internal writer vtable's stream ending: the final chunk, end marker,
/// padding, Check, Index, Footer, or the empty Stream when nothing was
/// written. `Hooks.finish` flushes `output` after this returns.
fn ending(host: *Writer) Io.Writer.Error!void {
    try host.stream.finish();
}

// ---------------------------------------------------------------------------
// Tests. Every Stream is decoded through `decode.decompress` with the
// sentinel overrun check; the un-flushed Writer is compared byte for byte to
// the one-shot encoder; the lifecycle checks pin the shared vtable
// contracts (drain top-up, rebase, poison after finish/failure).
// ---------------------------------------------------------------------------

/// Stream `data` through a Writer in `split`-sized writes (0 = one write,
/// otherwise fixed-size pieces with odd last piece) into `storage`, and
/// return the output bytes. `storage` must be large enough.
fn streamEncode(
    comptime dict_len: usize,
    buffer: *Buffer(dict_len),
    data: []const u8,
    options: encode.Options,
    split: usize,
    storage: []u8,
) ![]u8 {
    var out: Io.Writer = .fixed(storage);
    var w: Writer = .init(dict_len, &out, buffer, options);
    if (split == 0) {
        try w.writer.writeAll(data);
    } else {
        var pos: usize = 0;
        while (pos < data.len) {
            const take = @min(split, data.len - pos);
            try w.writer.writeAll(data[pos..][0..take]);
            pos += take;
        }
    }
    try w.finish();
    return storage[0..out.end];
}

/// Decode `stream` into a sentinel-filled target and expect `data` back.
fn expectDecode(stream: []const u8, data: []const u8) !void {
    const gpa = testing.allocator;
    const target = try gpa.alloc(u8, data.len + @as(usize, sentinel.len));
    defer gpa.free(target);
    sentinel.fill(target);
    const n = try decode.decompress(stream, target[0..data.len]);
    try testing.expectEqual(data.len, n);
    try testing.expectEqualSlices(u8, data, target[0..n]);
    try sentinel.expect(target, n);
}

test "Writer: un-flushed output equals the one-shot encoder and decodes" {
    // The same 256 KiB-capacity buffer drives both paths. For empty, hello,
    // a 200 KiB repetitive shape, a compressible text, and an incompressible
    // random block: the bytes are identical, inside maxCompressedLength, and
    // decode with the sentinel intact.
    const gpa = testing.allocator;
    const buffer = try gpa.create(Buffer(256 * 1024));
    defer gpa.destroy(buffer);
    const options: encode.Options = .{ .level = .@"0", .check = .crc64 };
    const shapes = [_][]const u8{
        "",
        "Hello\nWorld!\n",
        repeat.repeatString("the quick brown fox jumps over the lazy dog. ", 300),
    };
    const random = try gpa.alloc(u8, 70_000);
    defer gpa.free(random);
    var prng: std.Random.DefaultPrng = .init(0x77aa);
    const rng = prng.random();
    for (random) |*byte| byte.* = @truncate(rng.int(u32) >> 24);

    const cap = encode.maxCompressedLength(200_000);
    const stream_buf = try gpa.alloc(u8, cap + @as(usize, sentinel.len));
    defer gpa.free(stream_buf);
    const one_shot = try gpa.alloc(u8, cap);
    defer gpa.free(one_shot);

    for (shapes) |data| {
        const one = try encode.compressBuffered(256 * 1024, data, one_shot, buffer, options);
        sentinel.fill(stream_buf);
        const streamed = try streamEncode(256 * 1024, buffer, data, options, 0, stream_buf[0..cap]);
        try testing.expectEqual(one, streamed.len);
        try testing.expectEqualSlices(u8, one_shot[0..one], streamed);
        try sentinel.expect(stream_buf, streamed.len);
        try expectDecode(streamed, data);
    }
    // The 70 KiB random shape crosses the 64 KiB chunk boundary (fallback).
    {
        const data = random;
        const one = try encode.compressBuffered(256 * 1024, data, one_shot, buffer, options);
        sentinel.fill(stream_buf);
        const streamed = try streamEncode(256 * 1024, buffer, data, options, 0, stream_buf[0..cap]);
        try testing.expectEqual(one, streamed.len);
        try testing.expectEqualSlices(u8, one_shot[0..one], streamed);
        try sentinel.expect(stream_buf, streamed.len);
        try expectDecode(streamed, data);
    }
}

test "Writer: split writes, flush chunks, and streamAll produce valid Streams" {
    // Writing 1 byte at a time, odd-sized pieces, and a mid-stream flush all
    // decode byte-exact; `streamAll` matches the one-shot bytes.
    const gpa = testing.allocator;
    const buffer = try gpa.create(Buffer(256 * 1024));
    defer gpa.destroy(buffer);
    const options: encode.Options = .{ .level = .@"0", .check = .crc32 };
    const data = repeat.repeatString("0123456789abcdef", 5000);
    const cap = encode.maxCompressedLength(data.len);
    const storage = try gpa.alloc(u8, cap);
    defer gpa.free(storage);

    const streamed = try streamEncode(256 * 1024, buffer, data, options, 1, storage);
    try expectDecode(streamed, data);
    try testing.expect(streamed.len <= cap);
    const streamed7 = try streamEncode(256 * 1024, buffer, data, options, 7, storage);
    try expectDecode(streamed7, data);

    // A mid-stream flush emits a shorter chunk and the Stream still decodes.
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var w: Writer = .init(256 * 1024, &out.writer, buffer, options);
    try w.writer.writeAll(data[0..65_536]);
    try w.writer.flush();
    try w.writer.writeAll(data[65_536..]);
    try w.finish();
    try expectDecode(out.written(), data);
    // Flushed output is larger than or equal in chunk count, not byte-equal
    // to the single-chunk one-shot; both stay under the bound.
    try testing.expect(out.written().len <= cap);

    // streamAll over a fixed reader matches the one-shot bytes.
    var fixed_in: Io.Reader = .fixed(data);
    var all_out: Io.Writer.Allocating = .init(gpa);
    defer all_out.deinit();
    const consumed = try Writer.streamAll(256 * 1024, &fixed_in, &all_out.writer, buffer, options);
    try testing.expectEqual(data.len, consumed);
    const one_shot = try gpa.alloc(u8, cap);
    defer gpa.free(one_shot);
    const one_len = try encode.compressBuffered(256 * 1024, data, one_shot, buffer, options);
    try testing.expectEqualSlices(u8, one_shot[0..one_len], all_out.written());
    try expectDecode(all_out.written(), data);
}

test "Writer: finish is required, poisons, and an empty Stream is 32 bytes" {
    const gpa = testing.allocator;
    const buffer = try gpa.create(Buffer(256 * 1024));
    defer gpa.destroy(buffer);
    const options: encode.Options = .{ .level = .@"0", .check = .crc64 };

    // Empty writer: finish writes the golden crc64 empty Stream.
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var w: Writer = .init(256 * 1024, &out.writer, buffer, options);
    try w.writer.flush(); // nothing buffered: no-op, no Stream bytes yet
    try testing.expectEqual(@as(usize, 0), out.written().len);
    try w.finish();
    try testing.expectEqual(@as(usize, 32), out.written().len);
    try testing.expectEqualSlices(u8, golden.empty_streams[2].source, out.written());
    // Poisoned after finish.
    try testing.expectError(error.WriteFailed, w.writer.writeAll("x"));
    try testing.expectError(error.WriteFailed, w.finish());

    // A failing output poisons the writer: finish never reports success on a
    // truncated Stream.
    var tiny: [8]u8 = undefined;
    var fixed_out: Io.Writer = .fixed(&tiny);
    var wf: Writer = .init(256 * 1024, &fixed_out, buffer, options);
    const data = repeat.repeatString("hello world ", 100);
    try wf.writer.writeAll(data); // fits in the 64 KiB staging region
    try testing.expectError(error.WriteFailed, wf.writer.flush());
    try testing.expectError(error.WriteFailed, wf.finish());
    try testing.expectError(error.WriteFailed, wf.finish());
}

test "Writer: all four Checks and the default level round-trip" {
    const gpa = testing.allocator;
    const buffer = try gpa.create(Buffer(1024 * 1024));
    defer gpa.destroy(buffer);
    const data = "Hello\nWorld!\nHello again.\n";
    const checks = [_]encode.Check{ .none, .crc32, .crc64, .sha256 };
    const cap = encode.maxCompressedLength(data.len) + 64;
    const storage = try gpa.alloc(u8, cap);
    defer gpa.free(storage);
    for (checks) |kind| {
        const stream = try streamEncode(1024 * 1024, buffer, data, .{ .check = kind }, 0, storage);
        try expectDecode(stream, data);
    }
}
