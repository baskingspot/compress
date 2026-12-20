//! `bzip2.Reader`: a decompressing `Io.Reader` over one bzip2 stream.
//!
//! Read through `&r.reader`: decoded bytes are served from the `selectors`
//! region of the caller's `Buffer` (18,002 bytes), and the stream ends with
//! `error.EndOfStream` at its exact last byte — the byte holding the
//! footer's last CRC bit — so the input position at a clean end is the next
//! stream's first byte (`streamAll` walks them). A failed read returns
//! `error.ReadFailed` and the detail is in `err`.
//!
//! One block at a time: the entropy layers fill the block workspace in
//! `Buffer` when no output is pending; `block.emit` then expands RLE1 lazily
//! into the serving region across fills, so no 46 MB block expansion buffer
//! is allocated. Because the serving region is the buffer's `selectors`
//! array, a contiguous `peek` or `take` cannot cross a block boundary while
//! earlier output is unconsumed; such a request fails with `StreamTooLong`.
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
const State = internal.reader.State;
const VTable = internal.reader.VTable;
const sentinel = internal.sentinel;
const repeat = @import("../repeat.zig");
const bits = @import("bits.zig");
const block = @import("block.zig");
const decode = @import("decode.zig");
const frame = @import("frame.zig");
const golden = @import("golden.zig");

/// The caller-owned block workspace: the same type and layout as the
/// one-shot decoder's `decode.Buffer` (3,637,440 bytes). The reader serves
/// decoded bytes through its `selectors` array between block decodes.
pub const Buffer = decode.Buffer;

/// The reader's error set: the one-shot decoder's `DecompressError` without
/// `BufferTooSmall` (the reader has no target cap), plus the three names
/// this layer adds. `err` holds one of these once `state == .failed`; the
/// `Io.Reader` interface itself reports only `error.ReadFailed` or
/// `error.EndOfStream`.
pub const Error = error{
    /// The input ended before the stream did.
    Truncated,
    /// `BZh[1-9]` was violated.
    BadHeader,
    /// A 48-bit block or end marker is not one of the two valid patterns.
    BadBlockMagic,
    /// The symbol map is empty.
    BadSymbolMap,
    /// nGroups is outside 2..6.
    BadTreeCount,
    /// nSelectors is zero.
    BadSelectorCount,
    /// A selector value reaches nGroups, or the list runs out.
    BadSelector,
    /// A code length leaves 1..20.
    BadCodeLength,
    /// A Huffman bit pattern is outside the declared alphabet (or past the
    /// 20-bit cap).
    BadHuffmanCode,
    /// The RLE2 run accumulator reaches 2 MiB.
    BadRunLength,
    /// The block symbol count reaches `100000 * level`.
    BlockOverflow,
    /// origPtr is outside the block.
    BadOrigPtr,
    /// The inverse-BWT tables or walk pointer are out of bounds.
    BadBwt,
    /// RLE1 ends on four equal bytes with no count byte.
    BadRle,
    /// A block's CRC-32/BZIP2 does not match.
    WrongBlockChecksum,
    /// The footer's combined CRC does not match.
    WrongStreamChecksum,
    /// A contiguous request (`peek`, `take`, ...) is larger than the serving
    /// region can hold at the consumer's position, or would cross a block
    /// boundary while earlier output is unconsumed. A consumer can cause
    /// it, so it is an error and not an assert.
    StreamTooLong,
    /// The input reader failed with `error.ReadFailed`.
    ReadFailed,
    /// The clean end of the stream. The interface reports it as
    /// `error.EndOfStream`; it is never recorded in `err`.
    EndOfStream,
};

comptime {
    // The README's set: every one-shot name except BufferTooSmall, plus the
    // three this layer adds. A name the reader forgot, or one it invented,
    // fails the build here.
    @setEvalBranchQuota(100_000);
    const own = [_][]const u8{ "StreamTooLong", "ReadFailed", "EndOfStream" };
    const one_shot = @typeInfo(decode.DecompressError).error_set.error_names.?;
    const mine = @typeInfo(Error).error_set.error_names.?;
    assert(mine.len == one_shot.len - 1 + own.len);
    for (one_shot) |want| {
        var found = false;
        for (mine) |entry| {
            if (std.mem.eql(u8, entry, want)) found = true;
        }
        // BufferTooSmall is the one name the reader does not carry: there
        // is no target cap, the stream is drained as it decodes.
        assert(found == !std.mem.eql(u8, want, "BufferTooSmall"));
    }
    for (own) |name| {
        var found = false;
        for (mine) |entry| {
            if (std.mem.eql(u8, entry, name)) found = true;
        }
        assert(found);
    }
}

/// The reader's position across pump calls.
const Phase = enum {
    /// The 4-byte stream header (`BZh<level>`).
    header,
    /// A 48-bit block or end marker.
    magic,
    /// The block body's entropy layers; runs only when the serving region is
    /// empty because `block.read` writes the selectors array.
    block,
    /// Lazy RLE1 expansion into the serving region.
    emit,
    /// The footer is verified; the clean end is reported once no bytes were
    /// added in the current fill.
    end,
};

const Reader = @This();

reader: Io.Reader,
/// The stream's input, consumed exactly through the stream's last byte.
/// Later bytes stay unread, so the caller can start another `Reader` there.
/// Its buffer must hold at least one byte; `Io.Reader.fixed` always
/// qualifies.
input: *Io.Reader,
/// The caller-owned block workspace, in place.
buf: *Buffer,
/// The bit reader over the input window; its absolute bit position crosses
/// `StreamBits` attaches without losing the partial byte.
bit_reader: bits.BitReader,
/// The stream's level digit, 1..9, once the header is parsed.
level: u8,
phase: Phase,
/// The stream lifecycle (`src/internal/reader.zig`): `streaming` until the
/// stream's last byte is decoded (`done`) or a failure sticks (`failed`,
/// details in `err`).
state: State,
/// Detailed error once `state == .failed`; the interface reports
/// `error.ReadFailed`.
err: ?Error = null,

/// The `Io.Reader` entries, generated by `internal.reader.VTable`: the
/// sticky guard, the zero-length poll, and the fill-and-return-0 count come
/// from there. `pump` is this reader's fill; `rebase` owns the serving
/// region's capacity policy.
const vtable = VTable(Reader, pump, rebase).vtable;

/// Wrap `input` (one bzip2 stream) with `buffer` for the block workspace and
/// serving region. `input` needs a buffer of at least one byte;
/// `Io.Reader.fixed` always qualifies. `init` reads nothing from `input`
/// and allocates nothing.
///
/// Read through `&r.reader` (`stream`, the `read` family, the `peek`
/// family). Once the stream's last byte is decoded, reads return
/// `error.EndOfStream`. A malformed stream or a failing `input` returns
/// `error.ReadFailed`, and so does every later read, with the detail in
/// `err`. The reader consumes `input` exactly through the stream's last
/// byte and leaves any later bytes unread.
pub fn init(input: *Io.Reader, buffer: *Buffer) Reader {
    return .{
        .reader = .{
            .buffer = buffer.selectors[0..],
            .seek = 0,
            .end = 0,
            .vtable = &vtable,
        },
        .input = input,
        .buf = buffer,
        .bit_reader = .init(&[_]u8{}),
        .level = 0,
        .phase = .header,
        .state = .streaming,
    };
}

/// Decode every stream in `in` into `out` through `buffer`, and return the
/// total number of bytes written. The output is the concatenation of the
/// streams. Each stream is decoded as `init` describes, starting where the
/// previous one ended. An input that holds nothing at all decodes to zero
/// bytes (the walk's clean end); bytes at a start position that cannot begin
/// a stream fail `error.ReadFailed` (a header prefix that runs out is
/// `Truncated`, anything else `BadHeader`). `in` needs a buffer of at least
/// one byte; `Io.Reader.fixed` always qualifies. Does not allocate.
pub fn streamAll(
    in: *Io.Reader,
    out: *Io.Writer,
    buffer: *Buffer,
) Io.Reader.StreamRemainingError!usize {
    var rr: Reader = undefined;
    var served: usize = 0;
    while (true) {
        // A clean end between streams is the input's end; any byte where a
        // stream should start is parsed as one, so garbage returns an error.
        _ = in.peekByte() catch |err| switch (err) {
            error.EndOfStream => return served,
            else => |e| return e,
        };
        rr = .init(in, buffer);
        served += try rr.reader.streamRemaining(out);
    }
}

/// The vtable's fill. Failures go through `record`, so the interface sees
/// `error.ReadFailed` with the detail kept in `err`, or the clean
/// `error.EndOfStream` once the footer is verified.
fn pump(r: *Reader) Io.Reader.Error!usize {
    return r.record(r.fill());
}

/// The one place a detailed failure becomes the interface's coarse error.
fn record(r: *Reader, result: Error!usize) Io.Reader.Error!usize {
    return result catch |err| switch (err) {
        error.EndOfStream => {
            r.state = .done;
            return error.EndOfStream;
        },
        else => return r.fail(err),
    };
}

/// Record `err` as the sticky failure and return the interface's
/// `error.ReadFailed`. The serving region's unconsumed bytes are dropped,
/// so no partial output is trusted past an error (the flate and brotli
/// readers do the same).
fn fail(r: *Reader, err: Error) Io.Reader.Error {
    r.reader.seek = r.reader.end;
    return internal.reader.fail(Error, &r.state, &r.err, err);
}

/// One fill: the header, then the block/footer loop, then lazy RLE1
/// emission into the serving region. Returns the bytes added; zero only
/// when the serving region is full and the consumer has not drained it.
fn fill(r: *Reader) Error!usize {
    var added: usize = 0;
    while (true) {
        // A drained serving region restarts at the front: no consumer bytes
        // remain, so both the emit cursor and the next block's selectors may
        // reuse the region.
        if (r.reader.seek == r.reader.end) {
            r.reader.seek = 0;
            r.reader.end = 0;
        }
        switch (r.phase) {
            .header => {
                var bit_source = r.streamBits();
                const header = try frame.readStreamHeader(StreamBits, &bit_source);
                r.level = header.level;
                r.buf.state.combined_crc = 0;
                r.phase = .magic;
            },
            .magic => {
                var bit_source = r.streamBits();
                switch (try frame.readMagic(StreamBits, &bit_source)) {
                    .block => r.phase = .block,
                    .end => {
                        const stored = try frame.readCombinedCrc(StreamBits, &bit_source);
                        if (stored != r.buf.state.combined_crc) {
                            return error.WrongStreamChecksum;
                        }
                        bit_source.endStream();
                        r.phase = .end;
                        if (added == 0) return error.EndOfStream;
                        return added;
                    },
                }
            },
            .block => {
                // `block.read` writes the selectors serving region, so it
                // cannot run while earlier output is still unconsumed.
                if (r.reader.seek < r.reader.end) {
                    return if (added > 0) added else error.StreamTooLong;
                }
                var bit_source = r.streamBits();
                try block.read(StreamBits, &bit_source, r.buf, r.level);
                r.phase = .emit;
            },
            .emit => {
                if (r.reader.end == r.reader.buffer.len) {
                    return if (added > 0) added else error.StreamTooLong;
                }
                const target = r.reader.buffer[r.reader.end..];
                const out = try block.emit(r.buf, target);
                r.reader.end += out.written;
                added += out.written;
                if (out.done) {
                    r.phase = .magic;
                    if (added > 0) return added;
                } else {
                    // The block filled the serving region; the consumer
                    // drains it before the rest can be emitted.
                    return added;
                }
            },
            .end => {
                if (added == 0) return error.EndOfStream;
                return added;
            },
        }
    }
}

/// The bit source for this reader's input, for the layers generic over
/// `Bits`.
fn streamBits(r: *Reader) StreamBits {
    return .{ .r = r };
}

/// The `bits.BitReader` interface over the reader's input: the framing, the
/// tree descriptions, and the symbol stream are generic over this type
/// exactly as they are over the slice reader, so the streaming decode reads
/// the same code paths as the one-shot.
///
/// Every read pulls the next input window when the loaded slice runs out;
/// the input's end turns a starved read into `Truncated` and a failing
/// input into `ReadFailed`.
const StreamBits = struct {
    pub const ErrorSet = bits.Error || error{ReadFailed};

    r: *Reader,

    /// The next `n` bits, MSB-first. `error.Truncated` when the input ends
    /// before `n` bits are available; a failed read consumes nothing (the
    /// buffered bits stay for the retry, as a `Truncated` never resumes).
    pub fn take(self: *StreamBits, n: u6) ErrorSet!u32 {
        while (true) {
            if (self.r.bit_reader.take(n)) |value| return value else |_| {}
            if (!try self.pull()) return error.Truncated;
        }
    }

    /// Pull the next slice of the input into the bit reader. Returns false
    /// at the input's end, where the buffered bits are all that is left.
    ///
    /// The bytes the accumulator has loaded are handed back to the input
    /// first, so the read is forced even while the input's buffer still
    /// holds the byte the accumulator loaded from.
    fn pull(self: *StreamBits) ErrorSet!bool {
        const br = &self.r.bit_reader;
        const loaded = br.loadedBytes();
        self.r.input.toss(@intCast(loaded - br.source_base));
        const before = self.r.input.end - self.r.input.seek;
        var filled = true;
        // Bytes the input already buffers beyond the slice the reader was
        // attached to are new to it (the walk's `peekByte` may have primed
        // the buffer, and `.fixed` holds the whole slice from the start):
        // no read is forced then. Otherwise force one so the caller's
        // refill loop makes progress.
        if (br.source.len >= before) {
            while (self.r.input.end - self.r.input.seek <= before) {
                self.r.input.fillMore() catch |err| switch (err) {
                    error.EndOfStream => {
                        filled = false;
                        break;
                    },
                    error.ReadFailed => return error.ReadFailed,
                };
            }
        }
        br.attach(self.r.input.buffered(), loaded);
        return filled;
    }

    /// Hand the input back the bytes the stream consumed, so its position
    /// is the byte after the stream's last CRC bit and whatever follows is
    /// the caller's. The padding bits in that byte are ignored (T6).
    /// Idempotent: a second call consumes nothing more.
    fn endStream(self: *StreamBits) void {
        const br = &self.r.bit_reader;
        const consumed = br.bytesConsumed();
        assert(consumed == br.loadedBytes());
        assert(consumed >= br.source_base);
        const delta: usize = @intCast(consumed - br.source_base);
        assert(delta <= self.r.input.end - self.r.input.seek);
        self.r.input.toss(delta);
        br.attach(self.r.input.buffered(), consumed);
    }
};

/// The vtable's rebase hook: make room for `capacity` more contiguous bytes
/// at the consumer's position. A request larger than the serving region
/// fails with `StreamTooLong`, never an assert (std's own `rebase` asserts
/// here). Unconsumed bytes slide to the front, then the reader decodes
/// until the request is buffered or the stream ends.
fn rebase(r: *Reader, capacity: usize) Io.Reader.RebaseError!void {
    if (capacity > r.reader.buffer.len) return r.fail(error.StreamTooLong);
    if (r.reader.seek != 0) {
        const keep = r.reader.end - r.reader.seek;
        if (r.reader.seek >= keep) {
            // The ranges do not meet: a plain non-overlapping copy.
            fastmem.copy(u8, r.reader.buffer[0..keep], r.reader.buffer[r.reader.seek..][0..keep]);
        } else {
            fastmem.move(u8, r.reader.buffer[0..keep], r.reader.buffer[r.reader.seek..][0..keep]);
        }
        r.reader.seek = 0;
        r.reader.end = keep;
    }
    while (r.reader.end - r.reader.seek < capacity) {
        if (r.state != .streaming) return error.EndOfStream;
        const added = try r.record(r.fill());
        // `fill` adds nothing only when the serving region is full of
        // unconsumed bytes or the next block would clobber them; either is
        // a capacity the request exceeded.
        if (added == 0) return r.fail(error.StreamTooLong);
    }
}

// ---------------------------------------------------------------------------
// Tests. Spec: C:decompress.c:197-612, C:bzlib.c:824-849; T §2.2. The
// streams are `golden.zig`'s and the build's fixtures, verified against
// libbz2 1.0.8. Every successful streaming decode checks the served bytes
// and leaves the sink's bytes past the produced length untouched.
// ---------------------------------------------------------------------------

/// The buffered decoder state for the tests: static, as a caller keeps it.
var test_buffer: Buffer = undefined;

/// A test input that hands the reader `chunk_len` bytes per fill, so every
/// pull path runs: the bit reader's seam mid-integer, the tree descriptions
/// across fills, and the input buffer's rebase.
const Trickle = struct {
    source: []const u8,
    pos: usize = 0,
    chunk_len: usize,
    reader: Io.Reader,

    fn init(source: []const u8, chunk_len: usize, buffer: []u8) Trickle {
        assert(chunk_len >= 1);
        assert(buffer.len >= chunk_len);
        return .{
            .source = source,
            .chunk_len = chunk_len,
            .reader = .{ .buffer = buffer, .seek = 0, .end = 0, .vtable = &Trickle.vtable },
        };
    }

    const vtable: Io.Reader.VTable = .{ .stream = stream };

    fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const host: *Trickle = @alignCast(@fieldParentPtr("reader", r));
        if (host.pos == host.source.len) return error.EndOfStream;
        var n = @min(host.chunk_len, host.source.len - host.pos);
        n = @min(n, @backingInt(limit));
        const written = try w.write(host.source[host.pos..][0..n]);
        host.pos += written;
        return written;
    }
};

/// Decode `stream` through a streaming `Reader` into a sentinel-filled
/// target with slack, and check the output, the tail, the boundary and the
/// sticky clean end.
fn expectStream(stream: []const u8, expected: []const u8) !void {
    const guard_len = 64;
    const target = try testing.allocator.alloc(u8, expected.len + guard_len);
    defer testing.allocator.free(target);
    sentinel.fill(target);
    var fixed_in: Io.Reader = .fixed(stream);
    var r: Reader = .init(&fixed_in, &test_buffer);
    var w: Io.Writer = .fixed(target);
    const served = try r.reader.streamRemaining(&w);
    try testing.expectEqual(expected.len, served);
    try testing.expectEqualSlices(u8, expected, target[0..served]);
    try sentinel.expect(target, served);
    try testing.expect(r.err == null);
    try testing.expectEqual(stream.len, fixed_in.seek);
    // The clean end is sticky.
    var sink: Io.Writer.Discarding = .init(&.{});
    try testing.expectError(error.EndOfStream, r.reader.stream(&sink.writer, .unlimited));
}

/// Decode `stream` through a streaming `Reader` and expect `want` in `err`
/// with the sticky interface failure.
fn expectStreamError(stream: []const u8, want: Error) !void {
    var fixed_in: Io.Reader = .fixed(stream);
    var r: Reader = .init(&fixed_in, &test_buffer);
    var plain: Io.Writer.Allocating = .init(testing.allocator);
    defer plain.deinit();
    try testing.expectError(error.ReadFailed, r.reader.streamRemaining(&plain.writer));
    try testing.expectEqual(want, r.err.?);
    var sink: Io.Writer.Discarding = .init(&.{});
    try testing.expectError(error.ReadFailed, r.reader.stream(&sink.writer, .unlimited));
}

test "Reader: the buffer and error vocabulary are the README's" {
    try testing.expectEqual(@as(usize, 3_637_440), @sizeOf(Buffer));
    try testing.expectEqual(@sizeOf(decode.Buffer), @sizeOf(Buffer));
    // 17 one-shot names minus BufferTooSmall, plus this layer's three.
    try testing.expectEqual(@as(usize, 19), @typeInfo(Error).error_set.error_names.?.len);
}

test "Reader: the README's streaming shape decodes a stream" {
    // The README's Usage shape: heap Buffer, `init`, `streamRemaining`.
    const buffer = try testing.allocator.create(Buffer);
    defer testing.allocator.destroy(buffer);
    var in: Io.Reader = .fixed(golden.hello_world[0..]);
    var r: Reader = .init(&in, buffer);
    var plain: Io.Writer.Allocating = .init(testing.allocator);
    defer plain.deinit();
    _ = try r.reader.streamRemaining(&plain.writer);
    try testing.expectEqualStrings("Hello, world!", plain.written());
    try testing.expect(r.err == null);
    try testing.expectEqual(golden.hello_world.len, in.seek);
}

test "Reader: the golden corpus decodes byte-exact through the streaming path" {
    // Every hand-built and dsnet shape, the Go inline vectors, and the
    // two-block stream.
    try expectStream(&golden.min_sym_map, &[_]u8{0x00});
    try expectStream(&golden.junk_padding, &[_]u8{0x00});
    try expectStream(&golden.hello_world, "Hello, world!");
    try expectStream(&golden.hello_world_two_blocks, "Hello, world!Hello, world!");
    try expectStream(fixtures.max_tree_sels_bz2, "Hello, world!");
    try expectStream(&golden.go_hello_world, "hello world\n");
    try expectStream(&golden.go_zeros_32, repeat.repeatString("\x00", 32));
    try expectStream(&golden.go_random_rle1, &golden.go_random_rle1_plain);
    try expectStream(&golden.prefix_trees_1, "03791589269");
    try expectStream(&golden.prefix_trees_2, "071876222607");
    try expectStream(&golden.non_reversible_bwt, golden.a404);
    try expectStream(&golden.rle1_1, repeat.repeatString("A", 259));
    try expectStream(&golden.rle1_2, "AAAA");
    try expectStream(&golden.rle1_4, "AAAAAAAA");
    try expectStream(&golden.rle1_5, "AAAAAAAA");
    try expectStream(&golden.randomized_stream, &golden.randomized_plain);
    const multi = repeat.repeatString("abcdefghij", 12_000);
    try expectStream(&golden.two_block_level1, multi);
}

test "Reader: every empty stream decodes to nothing" {
    for (&golden.empty_streams) |*stream| {
        try expectStream(stream, "");
    }
}

test "Reader: a block larger than the serving region resumes across fills" {
    // RLE2-1 expands to 2,020,000 bytes: 113 fills of the 18,002-byte
    // serving region, half 'a' bytes checked through a bounded writer.
    var in: Io.Reader = .fixed(&golden.rle2_1);
    var r: Reader = .init(&in, &test_buffer);
    const first = try r.reader.peek(16);
    try testing.expectEqualStrings("aaaaaaaaaaaaaaaa", first);
    var served: usize = 0;
    var sink: Io.Writer.Discarding = .init(&.{});
    while (true) {
        const n = r.reader.stream(&sink.writer, .unlimited) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return error.TestUnexpectedResult,
            error.WriteFailed => unreachable,
        };
        served += n;
        // A call that only pumps returns 0 before the next one serves the
        // filled region; the loop is bounded by the stream's 2,020,000 B.
        try testing.expect(served <= 2_020_000);
    }
    try testing.expectEqual(@as(usize, 2_020_000), served);
    try testing.expect(r.err == null);
    try testing.expectEqual(golden.rle2_1.len, in.seek);
}

test "Reader: the walk decodes concatenated streams and refuses a bad tail" {
    // T4 — one stream per Reader, streamAll walks at the boundary.
    var framed: Io.Writer.Allocating = .init(testing.allocator);
    defer framed.deinit();
    const stream = try testing.allocator.dupe(u8, &golden.hello_world);
    defer testing.allocator.free(stream);
    try framed.writer.writeAll(stream);
    try framed.writer.writeAll(stream);
    var in: Io.Reader = .fixed(framed.written());
    var plain: Io.Writer.Allocating = .init(testing.allocator);
    defer plain.deinit();
    const served = try streamAll(&in, &plain.writer, &test_buffer);
    try testing.expectEqual(@as(usize, 26), served);
    try testing.expectEqualStrings("Hello, world!Hello, world!", plain.written());
    try testing.expectEqual(framed.written().len, in.seek);

    // The Go concatenated vector and the dsnet two-stream vector.
    try expectStreamAll(&golden.go_concatenated, 24);
    try expectStreamAll(&golden.hello_world_two_streams, 26);

    // All nine empty streams walk cleanly and consume every byte.
    var nine: [14 * 9]u8 = undefined;
    for (&nine, 0..) |*byte, i| {
        const source = golden.empty_streams[i / 14][i % 14];
        byte.* = source;
    }
    var nine_in: Io.Reader = .fixed(&nine);
    var sink: Io.Writer.Discarding = .init(&.{});
    try testing.expectEqual(@as(usize, 0), try streamAll(&nine_in, &sink.writer, &test_buffer));
    try testing.expectEqual(nine.len, nine_in.seek);

    // Zero bytes is the walk's clean end.
    var empty_in: Io.Reader = .fixed("");
    try testing.expectEqual(@as(usize, 0), try streamAll(&empty_in, &sink.writer, &test_buffer));

    // Trailing garbage after a valid stream: the walk reports ReadFailed;
    // the next Reader at the tail carries BadHeader in err.
    var tail: Io.Writer.Allocating = .init(testing.allocator);
    defer tail.deinit();
    try tail.writer.writeAll(stream);
    try tail.writer.writeAll("XYZ");
    var tail_in: Io.Reader = .fixed(tail.written());
    try testing.expectError(error.ReadFailed, streamAll(&tail_in, &sink.writer, &test_buffer));
    var tail_in2: Io.Reader = .fixed(tail.written());
    var first: Reader = .init(&tail_in2, &test_buffer);
    _ = try first.reader.streamRemaining(&plain.writer);
    try testing.expectEqual(stream.len, tail_in2.seek);
    var second: Reader = .init(&tail_in2, &test_buffer);
    var scratch: Io.Writer.Allocating = .init(testing.allocator);
    defer scratch.deinit();
    try testing.expectError(error.ReadFailed, second.reader.streamRemaining(&scratch.writer));
    try testing.expectEqual(Error.BadHeader, second.err.?);

    // A trailing header prefix that runs out is Truncated, not BadHeader.
    for ([_][]const u8{ "B", "BZ", "BZh" }) |prefix| {
        var prefix_buf: [64]u8 = undefined;
        fastmem.copy(u8, prefix_buf[0..stream.len], stream);
        fastmem.copy(u8, prefix_buf[stream.len..][0..prefix.len], prefix);
        var prefix_in: Io.Reader = .fixed(prefix_buf[0 .. stream.len + prefix.len]);
        var pr: Reader = .init(&prefix_in, &test_buffer);
        _ = try pr.reader.streamRemaining(&scratch.writer);
        try testing.expectEqual(stream.len, prefix_in.seek);
        var tr: Reader = .init(&prefix_in, &test_buffer);
        try testing.expectError(error.ReadFailed, tr.reader.streamRemaining(&scratch.writer));
        try testing.expectEqual(Error.Truncated, tr.err.?);
    }
}

/// `streamAll` over `source`, expecting `expected_len` decoded bytes.
fn expectStreamAll(source: []const u8, expected_len: usize) !void {
    var in: Io.Reader = .fixed(source);
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const served = try streamAll(&in, &out.writer, &test_buffer);
    try testing.expectEqual(expected_len, served);
    try testing.expectEqual(source.len, in.seek);
}

test "Reader: the boundary is exact and a second stream stays unread" {
    const stream = &golden.hello_world_two_streams;
    var in: Io.Reader = .fixed(stream);
    var r: Reader = .init(&in, &test_buffer);
    var plain: Io.Writer.Allocating = .init(testing.allocator);
    defer plain.deinit();
    _ = try r.reader.streamRemaining(&plain.writer);
    try testing.expectEqualStrings("Hello, world!", plain.written());
    try testing.expectEqual(golden.hello_world.len, in.seek);
    try testing.expectEqual(@as(u8, 'B'), try in.peekByte());
}

test "Reader: the machinery — polls, peeks, and the serving region's room" {
    // Zero-length poll with bytes buffered answers 0 without filling.
    var in: Io.Reader = .fixed(&golden.hello_world);
    var r: Reader = .init(&in, &test_buffer);
    const peeked = try r.reader.peek(4);
    try testing.expectEqualStrings("Hell", peeked);
    var sink: Io.Writer.Discarding = .init(&.{});
    try testing.expectEqual(@as(usize, 0), try r.reader.stream(&sink.writer, .limited(0)));
    try testing.expect(r.err == null);
    // A contiguous request past the serving region is StreamTooLong, sticky.
    try testing.expectError(error.ReadFailed, r.reader.peek(r.reader.buffer.len + 1));
    try testing.expectEqual(Error.StreamTooLong, r.err.?);
    try testing.expectError(error.ReadFailed, r.reader.peek(1));
}

test "Reader: a peek past the end runs the footer check" {
    // A peek requesting more than the stream decodes must reach the footer:
    // a good footer ends the stream, a bad one surfaces WrongStreamChecksum,
    // never a clean end with the trailer unread.
    var target: [64]u8 = undefined;
    sentinel.fill(&target);
    var good_in: Io.Reader = .fixed(&golden.hello_world);
    var good: Reader = .init(&good_in, &test_buffer);
    try testing.expectError(error.EndOfStream, good.reader.peek(64));
    try testing.expect(good.err == null);
    // The 13 buffered bytes are still served.
    var w: Io.Writer = .fixed(&target);
    try testing.expectEqual(@as(usize, 13), try good.reader.stream(&w, .unlimited));
    try testing.expectEqualStrings("Hello, world!", target[0..13]);
    try sentinel.expect(&target, 13);

    var bad_in: Io.Reader = .fixed(&golden.bad_stream_crc);
    var bad: Reader = .init(&bad_in, &test_buffer);
    try testing.expectError(error.ReadFailed, bad.reader.peek(64));
    try testing.expectEqual(Error.WrongStreamChecksum, bad.err.?);
}

test "Reader: a peek cannot cross a block boundary while output is unconsumed" {
    // The serving region is the selectors array the next block's decode
    // overwrites, so a contiguous peek across the boundary fails
    // StreamTooLong; consuming the first block and peeking again works.
    var in: Io.Reader = .fixed(&golden.hello_world_two_blocks);
    var r: Reader = .init(&in, &test_buffer);
    try testing.expectError(error.ReadFailed, r.reader.peek(20));
    try testing.expectEqual(Error.StreamTooLong, r.err.?);

    var in2: Io.Reader = .fixed(&golden.hello_world_two_blocks);
    var r2: Reader = .init(&in2, &test_buffer);
    try testing.expectEqualStrings("Hello, world!", try r2.reader.take(13));
    try testing.expectEqualStrings("Hello, world!", try r2.reader.take(13));
    var sink: Io.Writer.Discarding = .init(&.{});
    try testing.expectError(error.EndOfStream, r2.reader.stream(&sink.writer, .unlimited));
}

test "Reader: a one-byte-at-a-time input decodes byte-exact" {
    // Every pull path runs: the bit reader's seam mid-integer, the tree
    // descriptions across fills, and the block's lazy emission with the
    // input arriving one byte per fill.
    var trickle_buffer: [4]u8 = undefined;
    var input: Trickle = .init(&golden.hello_world_two_blocks, 1, &trickle_buffer);
    var r: Reader = .init(&input.reader, &test_buffer);
    var plain: Io.Writer.Allocating = .init(testing.allocator);
    defer plain.deinit();
    _ = try r.reader.streamRemaining(&plain.writer);
    try testing.expectEqualStrings("Hello, world!Hello, world!", plain.written());
    try testing.expectEqual(golden.hello_world_two_blocks.len, input.pos);

    // The randomized stream through a 3-byte chunker too.
    var chunk_buffer: [8]u8 = undefined;
    var chunker: Trickle = .init(&golden.randomized_stream, 3, &chunk_buffer);
    var r2: Reader = .init(&chunker.reader, &test_buffer);
    var out2: Io.Writer.Allocating = .init(testing.allocator);
    defer out2.deinit();
    _ = try r2.reader.streamRemaining(&out2.writer);
    try testing.expectEqualSlices(u8, &golden.randomized_plain, out2.written());
    try testing.expectEqual(golden.randomized_stream.len, chunker.pos);
}

test "Reader: the serving region's bytes past the output are untouched" {
    // The streaming sentinel check: pre-fill `selectors`, then decode a
    // small stream whose output is shorter than the region.
    sentinel.fill(test_buffer.selectors[0..]);
    var in: Io.Reader = .fixed(&golden.hello_world);
    var r: Reader = .init(&in, &test_buffer);
    var plain: Io.Writer.Allocating = .init(testing.allocator);
    defer plain.deinit();
    _ = try r.reader.streamRemaining(&plain.writer);
    try testing.expectEqualStrings("Hello, world!", plain.written());
    // The last fill reset to the front and served 13 bytes; the rest of
    // the selectors region still holds the sentinel.
    try sentinel.expect(test_buffer.selectors[0..], 13);
}

test "Reader: every corruption class through the streaming path" {
    const cases = [_]struct { stream: []const u8, want: Error }{
        .{ .stream = &golden.bad_header_level, .want = error.BadHeader },
        .{ .stream = &golden.bad_header_magic, .want = error.BadHeader },
        .{ .stream = &golden.bad_block_magic, .want = error.BadBlockMagic },
        .{ .stream = &golden.bad_end_magic, .want = error.BadBlockMagic },
        .{ .stream = &golden.bad_block_crc, .want = error.WrongBlockChecksum },
        .{ .stream = &golden.bad_stream_crc, .want = error.WrongStreamChecksum },
        .{ .stream = &golden.bad_sym_map, .want = error.BadSymbolMap },
        .{ .stream = &golden.min_trees, .want = error.BadTreeCount },
        .{ .stream = &golden.min_tree_sels, .want = error.BadSelectorCount },
        .{ .stream = &golden.invalid_tree_sels_1, .want = error.BadSelector },
        .{ .stream = &golden.empty_block, .want = error.BadOrigPtr },
        .{ .stream = &golden.prefix_bits_2, .want = error.BadCodeLength },
        .{ .stream = &golden.prefix_trees_3, .want = error.BadHuffmanCode },
        .{ .stream = &golden.rle1_3, .want = error.BadRle },
        .{ .stream = &golden.rle2_2, .want = error.BlockOverflow },
        .{ .stream = &golden.rle2_6, .want = error.BadRunLength },
        .{ .stream = &golden.go_issue_8363, .want = error.Truncated },
        .{ .stream = fixtures.fail_issue5747_bz2, .want = error.BlockOverflow },
    };
    for (cases) |case| try expectStreamError(case.stream, case.want);
}

test "Reader: a stream cut short anywhere is Truncated, never a short decode" {
    const streams = [_][]const u8{
        &golden.hello_world,
        &golden.two_block_level1,
        &golden.min_sym_map,
        &golden.rle1_1,
    };
    for (streams) |stream| {
        for (0..stream.len) |n| {
            try expectStreamError(stream[0..n], error.Truncated);
        }
    }
    // Zero bytes is Truncated too.
    try expectStreamError("", error.Truncated);
}
