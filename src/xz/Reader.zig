//! xz.Reader: a decompressing `std.Io.Reader` over one `.xz` Stream, the
//! caller-owned `Buffer(dict_len)`, and the `streamOne`/`streamAll` pumps.
//!
//! A `Reader` decodes one Stream and stops at its exact end: the last byte of
//! the Stream Footer. Later bytes stay unread, so the caller can start
//! another `Reader` there; `streamAll` does this for a whole file, walking
//! concatenated Streams and four-byte null Stream Padding. `streamOne`
//! decodes one Stream in one call.
//!
//! The caller owns the decode buffer, `Buffer(dict_len)`: the dictionary ring
//! (`dict_len` bytes), the LZMA probability tables (28,270 bytes), a 64 KiB
//! chunk staging region, and a 128 KiB serving region. A Block whose LZMA2
//! dictionary exceeds `dict_len` fails `DictionaryTooLarge` at its Block
//! Header, before any payload byte. A contiguous `peek` or `take` of up to
//! 64 KiB is always served; a larger request can fail `StreamTooLong`. A
//! failed read returns `error.ReadFailed` and the detail is in `err`.
//!
//! Format: docs/specs/xz-file-format.txt and
//! docs/specs/lzma-specification.txt.

const std = @import("std");
const assert = std.debug.assert;
const print = std.debug.print;
const Io = std.Io;
const mem = std.mem;
const testing = std.testing;

const fastmem = @import("fastmem");

const internal = @import("../internal/root.zig");
const State = internal.reader.State;
const VTable = internal.reader.VTable;
const sentinel = internal.sentinel;
const check = @import("check.zig");
const frame = @import("frame.zig");
const golden = @import("golden.zig");
const lzma = @import("lzma.zig");
const lzma2 = @import("lzma2.zig");

/// The default dictionary cap, 8 MiB: the xz CLI's default preset `-6` and
/// liblzma's `LZMA_DICT_SIZE_DEFAULT`. `xz -9` (64 MiB) needs
/// `Buffer(64 * 1024 * 1024)` or the one-shot `decode.decompress`, whose
/// history is the caller's target.
pub const default_dict_len: usize = 8 * 1024 * 1024;

/// The serving region's size: 128 KiB, so any contiguous `peek` or `take`
/// up to 64 KiB always fits beside unconsumed bytes.
pub const serve_len: usize = 128 * 1024;

/// The LZMA2 chunk staging region: one chunk's maximum compressed size (or
/// one uncompressed chunk's payload), 64 KiB.
pub const chunk_len: usize = lzma2.max_compressed;

/// The caller-owned decode buffer for a `Reader` whose dictionary cap is
/// `dict_len`: the dictionary ring, the LZMA probability tables, one chunk's
/// staging region, and the serving region. `dict_len` must be at least 4096
/// (the format's smallest LZMA2 dictionary); any value above is legal,
/// including the format's 6/12/24 KiB sizes (the ring wraps by position, not
/// by a mask). `Buffer(0)` does not compile.
pub fn Buffer(comptime dict_len: usize) type {
    comptime assert(dict_len >= 4096);
    return struct {
        ring: [dict_len]u8,
        probs: lzma.Probs,
        chunk: [chunk_len]u8,
        serve: [serve_len]u8,
    };
}

/// `Buffer(default_dict_len)`: 8 MiB of ring plus 28,270 bytes of
/// probabilities, a 64 KiB chunk staging region, and a 128 KiB serving
/// region — about 8.2 MiB. Larger than a typical thread stack, so allocate
/// it.
pub const DefaultBuffer = Buffer(default_dict_len);

/// The reader's error set; `err` holds one of these once `state == .failed`.
/// It is `frame.Error` minus `BufferTooSmall` (the serving region is the
/// caller's buffer, not a sized target): the one-shot's named errors plus
/// `DictionaryTooLarge`, `StreamTooLong`, `ReadFailed`, and `EndOfStream`.
/// The `Io.Reader` interface itself reports only `error.ReadFailed` or
/// `error.EndOfStream`.
pub const Error = error{
    DictionaryTooLarge,
    StreamTooLong,
    Truncated,
    BadVli,
    BadMagic,
    BadFooterMagic,
    BadStreamFlags,
    UnsupportedCheck,
    WrongStreamHeaderChecksum,
    WrongStreamFooterChecksum,
    BadBackwardSize,
    WrongStreamFlags,
    BadBlockHeader,
    BadPadding,
    UnsupportedFilter,
    BadFilterProperties,
    WrongBlockSize,
    WrongUncompressedSize,
    WrongBlockHeaderChecksum,
    WrongChecksum,
    WrongIndexChecksum,
    BadIndex,
    IndexMismatch,
    BadLzma2Control,
    BadLzma2Reset,
    BadLzmaProperties,
    InvalidRangeCode,
    CorruptInput,
    BadMatchDistance,
    UnexpectedEopm,
    DecompressedSizeMismatch,
    CompressedSizeMismatch,
    ReadFailed,
    EndOfStream,
};

comptime {
    // The reader's vocabulary is `frame.Error` minus `BufferTooSmall`, name
    // for name; adding or removing a name in either layer fails the build.
    @setEvalBranchQuota(100_000);
    const full = @typeInfo(frame.Error).error_set.error_names.?;
    const mine = @typeInfo(Error).error_set.error_names.?;
    assert(mine.len == full.len - 1);
    for (full) |want| {
        var found = false;
        for (mine) |entry| {
            if (mem.eql(u8, entry, want)) found = true;
        }
        assert(found == !mem.eql(u8, want, "BufferTooSmall"));
    }
}

/// The streaming host: an `Io.Reader` source, a dictionary ring, and the
/// serving region inside the caller's `Buffer`. Every output byte goes once
/// into the ring (history) and once into the serving region (the consumer),
/// and folds the Block Check.
const RingIo = struct {
    input: *Io.Reader,
    ring: []u8,
    ring_pos: usize,
    produced_epoch: u64,
    total_produced: u64,
    serve: []u8,
    serve_end: usize,
    chunk: []u8,
    check: check.State,

    pub fn readByte(self: *RingIo) error{ Truncated, ReadFailed }!u8 {
        self.input.fill(1) catch |err| switch (err) {
            error.EndOfStream => return error.Truncated,
            error.ReadFailed => return error.ReadFailed,
        };
        const byte = self.input.buffer[self.input.seek];
        self.input.toss(1);
        return byte;
    }

    pub fn readExact(self: *RingIo, dest: []u8) error{ Truncated, ReadFailed }!void {
        var taken: usize = 0;
        while (taken < dest.len) {
            if (self.input.seek == self.input.end) {
                self.input.fill(1) catch |err| switch (err) {
                    error.EndOfStream => return error.Truncated,
                    error.ReadFailed => return error.ReadFailed,
                };
            }
            const buffered = self.input.buffer[self.input.seek..self.input.end];
            const take = @min(buffered.len, dest.len - taken);
            fastmem.copy(u8, dest[taken..][0..take], buffered[0..take]);
            self.input.toss(take);
            taken += take;
        }
    }

    pub fn takeChunk(self: *RingIo, len: u32) error{ Truncated, ReadFailed }![]const u8 {
        const count: usize = len;
        assert(count <= self.chunk.len);
        try self.readExact(self.chunk[0..count]);
        return self.chunk[0..count];
    }

    pub fn room(self: *const RingIo) usize {
        return self.serve.len - self.serve_end;
    }

    pub fn shouldPause(self: *const RingIo, needed: u32) bool {
        return self.room() < needed;
    }

    pub fn uncompressedBatch(self: *const RingIo, remaining: usize) usize {
        return @min(remaining, self.room());
    }

    pub fn writeByte(self: *RingIo, byte: u8) error{BufferTooSmall}!void {
        if (self.room() == 0) return error.BufferTooSmall;
        self.serve[self.serve_end] = byte;
        const written = self.serve[self.serve_end..][0..1];
        self.serve_end += 1;
        self.pushHistory(&[_]u8{byte});
        self.check.update(written);
    }

    pub fn writeSlice(self: *RingIo, bytes: []const u8) error{BufferTooSmall}!void {
        if (self.room() < bytes.len) return error.BufferTooSmall;
        const written = self.serve[self.serve_end..][0..bytes.len];
        fastmem.copy(u8, written, bytes);
        self.serve_end += bytes.len;
        self.pushHistory(bytes);
        self.check.update(written);
    }

    pub fn writeMatch(self: *RingIo, dist0: u32, len: u32) error{BufferTooSmall}!void {
        if (self.room() < len) return error.BufferTooSmall;
        const start = self.serve_end;
        var i: u32 = 0;
        while (i < len) : (i += 1) {
            const byte = self.get(dist0);
            self.serve[self.serve_end] = byte;
            self.serve_end += 1;
            self.pushHistory(&[_]u8{byte});
        }
        self.check.update(self.serve[start..self.serve_end]);
    }

    pub fn get(self: *const RingIo, dist0: u32) u8 {
        const back: usize = @as(usize, dist0) + 1;
        const index = if (self.ring_pos >= back)
            self.ring_pos - back
        else
            self.ring.len - (back - self.ring_pos);
        return self.ring[index];
    }

    pub fn producedSinceReset(self: *const RingIo) u64 {
        return self.produced_epoch;
    }

    pub fn total(self: *const RingIo) u64 {
        return self.total_produced;
    }

    pub fn resetDictionary(self: *RingIo) void {
        self.ring_pos = 0;
        self.produced_epoch = 0;
    }

    pub fn beginBlock(self: *RingIo, kind: check.Kind) void {
        self.check = check.State.init(kind);
    }

    pub fn checkMatches(self: *const RingIo, stored: []const u8) bool {
        return self.check.matches(stored);
    }

    /// Append `bytes` to the dictionary ring and count them. `bytes.len` may
    /// exceed the ring: the loop wraps in segments.
    fn pushHistory(self: *RingIo, bytes: []const u8) void {
        var rest = bytes;
        while (rest.len > 0) {
            const n = @min(rest.len, self.ring.len - self.ring_pos);
            fastmem.copy(u8, self.ring[self.ring_pos..][0..n], rest[0..n]);
            self.ring_pos += n;
            if (self.ring_pos == self.ring.len) self.ring_pos = 0;
            rest = rest[n..];
        }
        self.produced_epoch += bytes.len;
        self.total_produced += bytes.len;
    }
};

const Engine = frame.Decoder(RingIo);

const Reader = @This();

/// The `Io.Reader` interface: read through `&r.reader`.
reader: Io.Reader,
/// The Stream's input, consumed exactly through the Stream Footer's last
/// byte. Its buffer must hold at least one byte; `Io.Reader.fixed` always
/// qualifies.
input: *Io.Reader,
/// The shared container engine (`frame.Decoder`), paused between LZMA
/// symbols when the serving region fills.
engine: Engine,
/// The serving region, `Buffer.serve`: the same bytes as `reader.buffer`.
serve: []u8,
/// The stream lifecycle (`src/internal/reader.zig`): `streaming` until the
/// Stream Footer is verified (`done`) or a failure sticks (`failed`, details
/// in `err`).
state: State,
/// Detailed error once `state == .failed`; the interface reports
/// `error.ReadFailed`.
err: ?Error,

const vtable = VTable(Reader, pump, rebase).vtable;

/// Read one `.xz` Stream from `input`, decoding through `buffer`.
/// `dict_len` is the largest LZMA2 dictionary the reader accepts, and
/// `buffer` must be a `Buffer(dict_len)`, which the compiler checks at the
/// call. `input` needs a buffer of at least one byte. `init` reads nothing
/// from `input` and allocates nothing.
///
/// Read through `&r.reader` (`stream`, the `read` family, the `peek` family).
/// Once the Stream Footer is verified, reads return `error.EndOfStream`. A
/// malformed Stream, a Block whose declared dictionary exceeds `dict_len`
/// (`DictionaryTooLarge`), or a failing `input` returns `error.ReadFailed`,
/// and so does every later read, with the detail in `err`. The reader
/// consumes `input` exactly through the Stream Footer's last byte and leaves
/// any later bytes unread.
///
/// A `peek` or `take` of up to 64 KiB is always served; a larger request can
/// fail with `error.ReadFailed` and `err == .StreamTooLong`. Do not move the
/// reader once you have started using it.
pub fn init(comptime dict_len: usize, input: *Io.Reader, buffer: *Buffer(dict_len)) Reader {
    const serve: []u8 = buffer.serve[0..];
    const io: RingIo = .{
        .input = input,
        .ring = buffer.ring[0..],
        .ring_pos = 0,
        .produced_epoch = 0,
        .total_produced = 0,
        .serve = serve,
        .serve_end = 0,
        .chunk = buffer.chunk[0..],
        .check = check.State.init(.none),
    };
    return .{
        .reader = .{
            .buffer = serve,
            .seek = 0,
            .end = 0,
            .vtable = &vtable,
        },
        .input = input,
        .engine = Engine.init(io, &buffer.probs, dict_len),
        .serve = serve,
        .state = .streaming,
        .err = null,
    };
}

/// Decode one Stream from `in` into `out` through `buffer` and return the
/// number of bytes written. `in` is consumed exactly through the Stream
/// Footer's last byte; later bytes (another Stream, Stream Padding, or
/// garbage) are left unread. An empty `in` fails, because no Stream began.
/// Failures are reported as `error.ReadFailed` (a malformed Stream or a
/// failing `in`) or `error.WriteFailed` (a failing `out`); drive a `Reader`
/// directly for the specific error in `err`. Does not allocate.
pub fn streamOne(
    comptime dict_len: usize,
    in: *Io.Reader,
    out: *Io.Writer,
    buffer: *Buffer(dict_len),
) Io.Reader.StreamRemainingError!usize {
    var rr: Reader = .init(dict_len, in, buffer);
    return rr.reader.streamRemaining(out);
}

/// Decode every Stream in `in` into `out` through `buffer` and return the
/// total number of bytes written. `in` is a standalone `.xz` file: Streams
/// concatenated with optional Stream Padding (null bytes in four-byte
/// groups, `§2.2`). Each Stream is decoded as in `streamOne`; between
/// Streams, padding is consumed four null bytes at a time. Input's end at a
/// Stream boundary or after whole padding groups is the walk's clean end, so
/// an empty `in` yields zero bytes. Any byte where a Stream should begin is
/// parsed as a Stream Header (garbage fails `error.ReadFailed`), and padding
/// that is not a multiple of four null bytes fails `error.ReadFailed`. As
/// with `streamOne`, the detail is not reported; drive a `Reader` for it.
/// Does not allocate.
pub fn streamAll(
    comptime dict_len: usize,
    in: *Io.Reader,
    out: *Io.Writer,
    buffer: *Buffer(dict_len),
) Io.Reader.StreamRemainingError!usize {
    var served: usize = 0;
    while (true) {
        const first = in.peekByte() catch |err| switch (err) {
            error.EndOfStream => return served,
            error.ReadFailed => return error.ReadFailed,
        };
        if (first == 0x00) {
            try skipStreamPadding(in);
            continue;
        }
        var rr: Reader = .init(dict_len, in, buffer);
        served += try rr.reader.streamRemaining(out);
    }
}

/// Consume Stream Padding: whole groups of four null bytes (`§2.2`). Stops
/// at input's end (a clean end after whole groups) or at the next non-null
/// byte (a Stream Header). A partial group or a nonzero byte inside a group
/// is `error.ReadFailed`.
fn skipStreamPadding(in: *Io.Reader) error{ReadFailed}!void {
    while (true) {
        const first = in.peekByte() catch |err| switch (err) {
            error.EndOfStream => return,
            error.ReadFailed => return error.ReadFailed,
        };
        if (first != 0x00) return;
        var i: usize = 0;
        while (i < 4) : (i += 1) {
            const byte = in.takeByte() catch |err| switch (err) {
                error.EndOfStream, error.ReadFailed => return error.ReadFailed,
            };
            if (byte != 0x00) return error.ReadFailed;
        }
    }
}

/// The vtable's fill: slide the unconsumed serving bytes to the front, run
/// the engine, and copy its serving position back to the interface.
fn pump(r: *Reader) Io.Reader.Error!usize {
    return r.record(r.fill());
}

/// The one place a detailed failure becomes the interface's coarse error:
/// the clean end passes through (`done`) and anything else goes to `fail`.
fn record(r: *Reader, result: Error!usize) Io.Reader.Error!usize {
    return result catch |err| switch (err) {
        error.EndOfStream => {
            r.state = .done;
            return error.EndOfStream;
        },
        else => return r.fail(err),
    };
}

/// Record `err` as the sticky failure and return `error.ReadFailed`. The
/// serving region's unconsumed bytes are dropped, so no partial output is
/// trusted past an error (as in the flate and zstd readers).
fn fail(r: *Reader, err: Error) Io.Reader.Error {
    r.reader.seek = r.reader.end;
    return internal.reader.fail(Error, &r.state, &r.err, err);
}

/// One fill: slide, run the engine, and sync the interface's `end` with the
/// serving region. `BufferTooSmall` is impossible here (the streaming host
/// never returns it); the engine's pause with no progress is
/// `error.StreamTooLong`, a consumer's contiguous request near the serving
/// region's capacity.
fn fill(r: *Reader) Error!usize {
    r.slideServe();
    const result = r.engine.fill() catch |err| switch (err) {
        error.BufferTooSmall => unreachable,
        else => |e| return e,
    };
    r.reader.end = r.engine.io.serve_end;
    return result;
}

/// Slide the serving region's unconsumed bytes to the front, keeping the
/// interface's `seek`/`end` and the engine's `serve_end` in step. The history
/// lives in the dictionary ring, not here, so only unconsumed bytes move.
fn slideServe(r: *Reader) void {
    const unconsumed = r.reader.end - r.reader.seek;
    if (r.reader.seek == 0) {
        r.engine.io.serve_end = unconsumed;
        return;
    }
    fastmem.move(u8, r.serve[0..unconsumed], r.serve[r.reader.seek..r.reader.end]);
    r.reader.seek = 0;
    r.reader.end = unconsumed;
    r.engine.io.serve_end = unconsumed;
}

/// The vtable's rebase hook: make `capacity` bytes contiguous at the
/// consumer's position by sliding and filling. A capacity larger than the
/// serving region, or a fill that cannot make progress, is a sticky
/// `StreamTooLong`. A clean end reached while filling (the Footer verified)
/// returns `error.EndOfStream` only after the engine verified it.
fn rebase(r: *Reader, capacity: usize) Io.Reader.RebaseError!void {
    r.slideServe();
    if (capacity > r.serve.len) return r.fail(error.StreamTooLong);
    while (r.reader.end - r.reader.seek < capacity) {
        const added = try r.record(r.fill());
        if (added == 0) return r.fail(error.StreamTooLong);
    }
}

// ---------------------------------------------------------------------------
// Tests. Spec: docs/specs/xz-file-format.txt (§2 Streams, §2.1 Stream,
// §2.1.1 Stream Header, §2.1.2 Stream Footer, §2.2 Stream Padding, §3
// Blocks, §3.4 Check, §4 Index, §5.3.1 LZMA2). Every decode is
// sentinel-checked: the target is pre-filled and the bytes past the served
// length must be untouched. The fixtures are `golden.zig`'s.
// ---------------------------------------------------------------------------

/// Decode `r` into `target` (sentinel-filled), returning the length.
fn decodeInto(r: *Reader, target: []u8) !usize {
    sentinel.fill(target);
    var w: Io.Writer = .fixed(target);
    const n = try r.reader.streamRemaining(&w);
    try testing.expectEqual(@as(?Error, null), r.err);
    return n;
}

test "Reader: the buffer type is the documented layout" {
    // dict_len bytes of ring, 28,270 bytes of probabilities, a 64 KiB chunk
    // staging region, and a 128 KiB serving region.
    try testing.expectEqual(@as(usize, 28_270), @sizeOf(lzma.Probs));
    try testing.expectEqual(
        @as(usize, 4096 + 28_270 + 65_536 + 131_072),
        @sizeOf(Buffer(4096)),
    );
    try testing.expectEqual(
        @as(usize, 8 * 1024 * 1024 + 28_270 + 65_536 + 131_072),
        @sizeOf(DefaultBuffer),
    );
}

test "Reader: the error set mirrors DecompressError minus BufferTooSmall" {
    const mine = @typeInfo(Error).error_set.error_names.?;
    for (@typeInfo(frame.Error).error_set.error_names.?) |want| {
        if (mem.eql(u8, want, "BufferTooSmall")) continue;
        var found = false;
        for (mine) |entry| {
            if (mem.eql(u8, entry, want)) found = true;
        }
        try testing.expect(found);
    }
    var has_buffer_too_small = false;
    for (mine) |entry| {
        if (mem.eql(u8, entry, "BufferTooSmall")) has_buffer_too_small = true;
    }
    try testing.expect(!has_buffer_too_small);
}

test "Reader: the golden hello and empty streams decode, exact boundary" {
    // The hand-composed Streams: each decodes to its payload and consumes
    // exactly its own bytes.
    const rbuf = try testing.allocator.create(DefaultBuffer);
    defer testing.allocator.destroy(rbuf);
    var target: [256]u8 = undefined;
    for (golden.empty_streams) |case| {
        var fixed_in: Io.Reader = .fixed(case.source);
        var r: Reader = .init(default_dict_len, &fixed_in, rbuf);
        const n = try decodeInto(&r, &target);
        try testing.expectEqual(@as(usize, 0), n);
        try testing.expectEqual(case.source.len, fixed_in.seek);
        try testing.expectEqual(State.done, r.state);
    }
    for (golden.hello_streams) |case| {
        var fixed_in: Io.Reader = .fixed(case.source);
        var r: Reader = .init(default_dict_len, &fixed_in, rbuf);
        const n = try decodeInto(&r, &target);
        try testing.expectEqualStrings(golden.hello_plain, target[0..n]);
        try sentinel.expect(&target, n);
        try testing.expectEqual(case.source.len, fixed_in.seek);
        try testing.expectEqual(State.done, r.state);
        // The clean end is sticky.
        var sink: Io.Writer.Discarding = .init(&.{});
        try testing.expectError(error.EndOfStream, r.reader.stream(&sink.writer, .unlimited));
        try testing.expectError(error.EndOfStream, r.reader.stream(&sink.writer, .unlimited));
    }
}

test "Reader: the golden fixture table through streamAll and the reader" {
    // Every fixture's `walk` and `expect`: good Streams decode byte-exact,
    // refusing ones fail; the one-shot/streamAll divergence (trailing bytes
    // after the first Stream) is pinned on both sides. The fixtures declare
    // LZMA2 dictionaries up to 1 MiB (good-1-lzma2-5.xz), so the buffer is
    // Buffer(1 MiB), allocated rather than stacked.
    const dict_len = 1024 * 1024;
    const rbuf = try testing.allocator.create(Buffer(dict_len));
    defer testing.allocator.destroy(rbuf);
    var target: [700 + @as(usize, sentinel.len)]u8 = undefined;
    for (golden.cases) |tc| {
        sentinel.fill(&target);
        var fixed_in: Io.Reader = .fixed(tc.source);
        var out: Io.Writer = .fixed(&target);
        const walk_result = Reader.streamAll(dict_len, &fixed_in, &out, rbuf);
        switch (tc.walk) {
            .ok => |want| {
                _ = walk_result catch |err| {
                    print("\nFAIL walk ({s}): {s}\n", .{ tc.desc, @errorName(err) });
                    return err;
                };
                try testing.expectEqual(want.len, out.end);
                try testing.expectEqualSlices(u8, want, target[0..out.end]);
                try sentinel.expect(&target, out.end);
                // The walk consumed the whole input at a clean end.
                try testing.expectEqual(tc.source.len, fixed_in.seek);
            },
            .fail => {
                try testing.expectError(error.ReadFailed, walk_result);
            },
        }
        // The one-shot expectation through a single Reader.
        sentinel.fill(&target);
        var one_in: Io.Reader = .fixed(tc.source);
        var one: Reader = .init(dict_len, &one_in, rbuf);
        var one_out: Io.Writer = .fixed(&target);
        switch (tc.expect) {
            .ok => |want| {
                const n = one.reader.streamRemaining(&one_out) catch |err| {
                    print("\nFAIL reader ({s}): {s}\n", .{ tc.desc, @errorName(err) });
                    return err;
                };
                try testing.expectEqual(want.len, n);
                try testing.expectEqualSlices(u8, want, target[0..n]);
                try sentinel.expect(&target, n);
                try testing.expectEqual(@as(?Error, null), one.err);
            },
            .fail_with => |want| {
                try testing.expectError(error.ReadFailed, one.reader.streamRemaining(&one_out));
                const got = one.err orelse return error.TestUnexpectedError;
                const want_err: Error = switch (want) {
                    error.BufferTooSmall => unreachable,
                    else => |e| e,
                };
                if (got != want_err) {
                    print("\nFAIL reader ({s}): err {t}, wanted {t}\n", .{
                        tc.desc,
                        got,
                        want_err,
                    });
                    return error.TestUnexpectedError;
                }
                try testing.expectEqual(State.failed, one.state);
                // Sticky: every later read reports the failure.
                try testing.expectError(error.ReadFailed, one.reader.streamRemaining(&one_out));
            },
        }
    }
}

test "Reader: the dictionary cap refuses before payload and accepts legal sizes" {
    // good-1-check-none.xz declares a 64 KiB LZMA2 dictionary: Buffer(4096)
    // refuses it at the Block Header, before any payload byte.
    var small_buf: Buffer(4096) = undefined;
    var target: [golden.small_dict_plain.len + @as(usize, sentinel.len)]u8 = undefined;
    sentinel.fill(&target);
    var fixed_in: Io.Reader = .fixed(golden.cases[4].source); // good-1-check-none.xz
    var r: Reader = .init(4096, &fixed_in, &small_buf);
    var out: Io.Writer = .fixed(&target);
    try testing.expectError(error.ReadFailed, r.reader.streamRemaining(&out));
    try testing.expectEqual(Error.DictionaryTooLarge, r.err.?);
    try sentinel.expect(&target, 0);

    // The 4 KiB-dictionary stream decodes through Buffer(4096), and through
    // a non-power-of-two Buffer(5000) that wraps the ring twice.
    var small_dict_buf: Buffer(4096) = undefined;
    var fixed_a: Io.Reader = .fixed(golden.small_dict_stream);
    var ra: Reader = .init(4096, &fixed_a, &small_dict_buf);
    const na = try decodeInto(&ra, target[0..golden.small_dict_plain.len]);
    try testing.expectEqualStrings(golden.small_dict_plain, target[0..na]);
    try sentinel.expect(&target, na);

    var odd_buf: Buffer(5000) = undefined;
    var fixed_b: Io.Reader = .fixed(golden.small_dict_stream);
    var rb: Reader = .init(5000, &fixed_b, &odd_buf);
    const nb = try decodeInto(&rb, target[0..golden.small_dict_plain.len]);
    try testing.expectEqualStrings(golden.small_dict_plain, target[0..nb]);
    try sentinel.expect(&target, nb);

    // The 6 KiB-dictionary stream needs Buffer(6144): Buffer(4096) refuses,
    // Buffer(6144) decodes.
    var fixed_c: Io.Reader = .fixed(golden.dict6k_stream);
    var six_refuse: Reader = .init(4096, &fixed_c, &small_dict_buf);
    var refuse_target: [16]u8 = undefined;
    var refuse_out: Io.Writer = .fixed(&refuse_target);
    try testing.expectError(error.ReadFailed, six_refuse.reader.streamRemaining(&refuse_out));
    try testing.expectEqual(Error.DictionaryTooLarge, six_refuse.err.?);

    var six_buf: Buffer(6144) = undefined;
    var fixed_d: Io.Reader = .fixed(golden.dict6k_stream);
    var six: Reader = .init(6144, &fixed_d, &six_buf);
    const nd = try decodeInto(&six, target[0..golden.small_dict_plain.len]);
    try testing.expectEqualStrings(golden.small_dict_plain, target[0..nd]);
    try sentinel.expect(&target, nd);
}

test "Reader: tiny input chunks decode across refills" {
    // A 1-byte input buffer runs every refill path: the Stream Header, Block
    // Header, VLI, chunk headers, chunk staging, the Index, and the Footer.
    var rbuf: Buffer(4096) = undefined;
    var target: [golden.small_dict_plain.len + @as(usize, sentinel.len)]u8 = undefined;
    for ([_]usize{ 1, 2, 3, 7, 16 }) |chunk_size| {
        var small: [16]u8 = undefined;
        var inner: Io.Reader = .fixed(golden.small_dict_stream);
        var limited: Io.Reader.Limited = .init(&inner, .unlimited, small[0..chunk_size]);
        var r: Reader = .init(4096, &limited.interface, &rbuf);
        const n = try decodeInto(&r, &target);
        try testing.expectEqual(golden.small_dict_plain.len, n);
        try testing.expectEqualStrings(golden.small_dict_plain, target[0..n]);
        try sentinel.expect(&target, n);
        try testing.expectEqual(golden.small_dict_stream.len, inner.seek);
    }
}

test "Reader: streamOne consumes one Stream and leaves the rest" {
    const rbuf = try testing.allocator.create(DefaultBuffer);
    defer testing.allocator.destroy(rbuf);
    const first = golden.hello_streams[1].source;
    const second = golden.hello_streams[3].source;
    var pair: [first.len + second.len]u8 = undefined;
    copyTest(pair[0..first.len], first);
    copyTest(pair[first.len..], second);
    var fixed_in: Io.Reader = .fixed(&pair);
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectEqual(
        @as(usize, 13),
        try Reader.streamOne(default_dict_len, &fixed_in, &out.writer, rbuf),
    );
    try testing.expectEqualStrings(golden.hello_plain, out.written());
    try testing.expectEqual(first.len, fixed_in.seek);
    // A second streamOne at the boundary decodes the second Stream.
    try testing.expectEqual(
        @as(usize, 13),
        try Reader.streamOne(default_dict_len, &fixed_in, &out.writer, rbuf),
    );
    try testing.expectEqualStrings("Hello\nWorld!\nHello\nWorld!\n", out.written());
    try testing.expectEqual(pair.len, fixed_in.seek);
}

test "Reader: streamAll walks concatenated Streams and four-byte padding" {
    // §2, §2.2 — two Streams back to back, with no padding, four-byte
    // padding, and eight-byte trailing padding. An empty input is zero
    // Streams; partial padding or garbage fails.
    const first = golden.hello_streams[1].source;
    const second = golden.hello_streams[2].source;
    const cases = [_]struct { pad_between: usize, pad_after: usize }{
        .{ .pad_between = 0, .pad_after = 0 },
        .{ .pad_between = 4, .pad_after = 4 },
        .{ .pad_between = 8, .pad_after = 8 },
    };
    const rbuf = try testing.allocator.create(DefaultBuffer);
    defer testing.allocator.destroy(rbuf);
    for (cases) |c| {
        var framed: [256]u8 = undefined;
        var at: usize = 0;
        copyTest(framed[at..][0..first.len], first);
        at += first.len;
        fastmem.set(u8, framed[at..][0..c.pad_between], 0);
        at += c.pad_between;
        copyTest(framed[at..][0..second.len], second);
        at += second.len;
        fastmem.set(u8, framed[at..][0..c.pad_after], 0);
        at += c.pad_after;
        var fixed_in: Io.Reader = .fixed(framed[0..at]);
        var out: Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try testing.expectEqual(
            @as(usize, 26),
            try Reader.streamAll(default_dict_len, &fixed_in, &out.writer, rbuf),
        );
        try testing.expectEqualStrings(
            "Hello\nWorld!\nHello\nWorld!\n",
            out.written(),
        );
        try testing.expectEqual(at, fixed_in.seek);
    }
    // Empty input: zero Streams, the clean end.
    var empty_in: Io.Reader = .fixed("");
    var empty_out: Io.Writer.Allocating = .init(testing.allocator);
    defer empty_out.deinit();
    try testing.expectEqual(
        @as(usize, 0),
        try Reader.streamAll(default_dict_len, &empty_in, &empty_out.writer, rbuf),
    );
    // One, two, and three bytes of trailing padding are not a four-byte
    // group: the walk fails. Five zeros is a group plus a partial group.
    for ([_]usize{ 1, 2, 3, 5 }) |pad| {
        var framed: [128]u8 = undefined;
        copyTest(framed[0..first.len], first);
        fastmem.set(u8, framed[first.len..][0..pad], 0);
        var fixed_in: Io.Reader = .fixed(framed[0 .. first.len + pad]);
        var out: Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try testing.expectError(
            error.ReadFailed,
            Reader.streamAll(default_dict_len, &fixed_in, &out.writer, rbuf),
        );
    }
    // Garbage after a Stream is parsed as the next Stream Header: BadMagic.
    const garbage_text = "not a stream";
    var garbage: [128]u8 = undefined;
    copyTest(garbage[0..first.len], first);
    garbage[first.len..][0..garbage_text.len].* = garbage_text.*;
    var g_in: Io.Reader = .fixed(garbage[0 .. first.len + garbage_text.len]);
    var g_out: Io.Writer.Allocating = .init(testing.allocator);
    defer g_out.deinit();
    try testing.expectError(
        error.ReadFailed,
        Reader.streamAll(default_dict_len, &g_in, &g_out.writer, rbuf),
    );
    // A Reader at that boundary records the specific error.
    var boundary_in: Io.Reader = .fixed(garbage[first.len .. first.len + garbage_text.len]);
    var boundary: Reader = .init(default_dict_len, &boundary_in, rbuf);
    var sink: Io.Writer.Discarding = .init(&.{});
    try testing.expectError(error.ReadFailed, boundary.reader.streamRemaining(&sink.writer));
    try testing.expectEqual(Error.BadMagic, boundary.err.?);
}

test "Reader: empty input is Truncated, and a corrupt Footer fails stickily" {
    const rbuf = try testing.allocator.create(DefaultBuffer);
    defer testing.allocator.destroy(rbuf);
    var in: Io.Reader = .fixed("");
    var r: Reader = .init(default_dict_len, &in, rbuf);
    var sink: Io.Writer.Discarding = .init(&.{});
    try testing.expectError(error.ReadFailed, r.reader.streamRemaining(&sink.writer));
    try testing.expectEqual(Error.Truncated, r.err.?);
    try testing.expectEqual(State.failed, r.state);
    try testing.expectError(error.ReadFailed, r.reader.stream(&sink.writer, .unlimited));
    try testing.expectError(error.ReadFailed, r.reader.peek(1));

    // A corrupt Footer CRC is reported after the Stream's output is served.
    const hello = golden.hello_streams[1].source;
    var bad: [128]u8 = undefined;
    copyTest(bad[0..hello.len], hello);
    bad[hello.len - 12] ^= 0x01;
    var bad_in: Io.Reader = .fixed(bad[0..hello.len]);
    var rb: Reader = .init(default_dict_len, &bad_in, rbuf);
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectError(error.ReadFailed, rb.reader.streamRemaining(&out.writer));
    try testing.expectEqualStrings(golden.hello_plain, out.written());
    try testing.expectEqual(Error.WrongStreamFooterChecksum, rb.err.?);
}

test "Reader: a zero-length poll does not fail the stream" {
    // std calls vtable.stream at limit 0 when bytes are buffered; the poll
    // answers 0 without filling.
    const rbuf = try testing.allocator.create(DefaultBuffer);
    defer testing.allocator.destroy(rbuf);
    var fixed_in: Io.Reader = .fixed(golden.hello_streams[1].source);
    var r: Reader = .init(default_dict_len, &fixed_in, rbuf);
    _ = try r.reader.peek(1);
    var sink: Io.Writer.Discarding = .init(&.{});
    try testing.expectEqual(@as(usize, 0), try r.reader.stream(&sink.writer, .limited(0)));
    try testing.expectEqual(@as(?Error, null), r.err);
    const rest = try r.reader.allocRemaining(testing.allocator, .unlimited);
    defer testing.allocator.free(rest);
    try testing.expectEqualStrings(golden.hello_plain, rest);
}

test "Reader: an over-the-end request verifies the Footer" {
    // The rebase path: a peek past the Stream's remaining output fills until
    // the engine verifies the Footer and reports EndOfStream. A corrupted
    // Footer must fail that request with the specific error, never a clean
    // EndOfStream.
    const rbuf = try testing.allocator.create(DefaultBuffer);
    defer testing.allocator.destroy(rbuf);
    const hello = golden.hello_streams[1].source;
    {
        var fixed_in: Io.Reader = .fixed(hello);
        var r: Reader = .init(default_dict_len, &fixed_in, rbuf);
        try testing.expectEqualStrings(golden.hello_plain[0..1], try r.reader.peek(1));
        try testing.expectError(error.EndOfStream, r.reader.peek(1000));
        try testing.expectEqual(State.done, r.state);
        try testing.expectEqual(@as(?Error, null), r.err);
        try testing.expectEqual(hello.len, fixed_in.seek);
    }
    // A corrupted Footer CRC fails at the same request with ReadFailed and
    // the detail in err; the bytes decoded before it are still served.
    var bad: [128]u8 = undefined;
    copyTest(bad[0..hello.len], hello);
    bad[hello.len - 12] ^= 0x01;
    var bad_in: Io.Reader = .fixed(bad[0..hello.len]);
    var rb: Reader = .init(default_dict_len, &bad_in, rbuf);
    try testing.expectEqualStrings(golden.hello_plain[0..1], try rb.reader.peek(1));
    try testing.expectError(error.ReadFailed, rb.reader.peek(1000));
    try testing.expectEqual(Error.WrongStreamFooterChecksum, rb.err.?);
    try testing.expectEqual(State.failed, rb.state);
}

test "Reader: a contiguous request past the serving region is StreamTooLong" {
    var rbuf: Buffer(4096) = undefined;
    var fixed_in: Io.Reader = .fixed(golden.small_dict_stream);
    var r: Reader = .init(4096, &fixed_in, &rbuf);
    // A request larger than the 128 KiB serving region is refused.
    try testing.expectError(error.ReadFailed, r.reader.peek(serve_len + 1));
    try testing.expectEqual(Error.StreamTooLong, r.err.?);
    var sink: Io.Writer.Discarding = .init(&.{});
    try testing.expectError(error.ReadFailed, r.reader.stream(&sink.writer, .unlimited));
    // A request up to 64 KiB always fits: a fresh reader serves peek(64 KiB)
    // on the 6,000-byte Stream by reaching the clean end instead.
    var other_buf: Buffer(4096) = undefined;
    var other_in: Io.Reader = .fixed(golden.small_dict_stream);
    var other: Reader = .init(4096, &other_in, &other_buf);
    try testing.expectError(error.EndOfStream, other.reader.peek(64 * 1024));
    try testing.expectEqual(@as(?Error, null), other.err);
    try testing.expectEqual(State.done, other.state);
}

test "Reader: a truncated Stream fails at every prefix" {
    // Every strict prefix of a real Stream ends `Truncated` (or fails
    // earlier inside a corrupt metadata field), never a clean end.
    const rbuf = try testing.allocator.create(DefaultBuffer);
    defer testing.allocator.destroy(rbuf);
    const source = golden.hello_streams[1].source;
    var target: [64 + @as(usize, sentinel.len)]u8 = undefined;
    var prefix: usize = 1;
    while (prefix < source.len) : (prefix += 1) {
        sentinel.fill(&target);
        var fixed_in: Io.Reader = .fixed(source[0..prefix]);
        var r: Reader = .init(default_dict_len, &fixed_in, rbuf);
        var out: Io.Writer = .fixed(&target);
        try testing.expectError(error.ReadFailed, r.reader.streamRemaining(&out));
        try sentinel.expect(&target, 64);
    }
}

/// A plain byte copy for test setup from comptime-constant streams: fastmem's
/// small aarch64 class loads a `@Vector` through a comptime pointer when the
/// length is comptime-known, which Zig refuses to evaluate at comptime.
fn copyTest(dest: []u8, source: []const u8) void {
    for (dest[0..source.len], source) |*d, s| d.* = s;
}
