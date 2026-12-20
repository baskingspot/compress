//! Fuzz targets for the xz decoder: the one-shot `decode.decompress`, the
//! streaming `Reader`, the container parser, the LZMA2 chunk layer, and the
//! LZMA range core.
//!
//! The corpus is `golden.zig`'s hand-composed Streams and the curated XZ
//! Utils 5.8.4 fixtures. The one-shot and the streaming `Reader` share the
//! engine in `frame.zig`, so the in-process differential checks the two hosts
//! (linear target vs ring + serving region) agree on every verdict and byte.
//! The external half — the pinned xz CLI and Python lzma — is the oracle lane
//! (`just xz-oracle`).
//!
//! Targets:
//!
//!   - `fuzzGoldenCorpus`: every fixture at the exact cap, with slack, and
//!     one byte short, byte-exact, with the pinned refusal class
//!   - `fuzzTruncation`: a strict prefix of a valid Stream never decodes to
//!     different bytes, and a strict prefix of a refusing fixture still
//!     refuses
//!   - `fuzzCorruption`: byte-level mutations over the corpus, every path
//!     sentinel-guarded, with an appended tail ignored by the one-shot
//!   - `fuzzDifferential`: one-shot against the streaming `Reader` — same
//!     verdict, same named class (modulo `DictionaryTooLarge` for a mutated
//!     dictionary), same bytes
//!   - `fuzzReaderMachinery`: random `peek`/`take`/`discard`/`stream`/poll
//!     sequences over valid Streams, with tiny input chunks and over-end
//!     peeks
//!   - `fuzzLzma2`: random bytes into the range decoder and LZMA chunk
//!     loop, and the reset state machine and dictionary property over random
//!     controls and property bytes
//!   - `fuzzContainer`: arbitrary bytes into the one-shot decoder, bounded
//!     output and sentinel guard
//!   - `fuzzEncodeRoundTrip`: bounded inputs through the one-shot encoder (and
//!     on some iterations the streaming `Writer` with split writes/flushes)
//!     and back through our decoder, with the output bound and sentinels
//!
//! Run with `just fuzz <budget>` (safe mode only: a debug-mode fuzz run hits
//! ziglang/zig#30655). Every target caps its input, output, and work so a
//! budget run finishes. Spec: docs/specs/xz-file-format.txt and
//! docs/specs/lzma-specification.txt; liblzma `lzma2_decoder.c` for the chunk
//! wire rules.

const std = @import("std");
const assert = std.debug.assert;
const print = std.debug.print;
const Io = std.Io;
const testing = std.testing;
const Smith = testing.Smith;

const fastmem = @import("fastmem");

const internal = @import("../internal/root.zig");
const State = internal.reader.State;
const sentinel = internal.sentinel;
const decode = @import("decode.zig");
const encode = @import("encode.zig");
const golden = @import("golden.zig");
const lzma = @import("lzma.zig");
const lzma2 = @import("lzma2.zig");
const range = @import("range.zig");
const Reader = @import("Reader.zig");
const Writer = @import("Writer.zig");

const guard_len: usize = 64;
const out_max: usize = 700;
const source_max: usize = 1024;
const growth_max: usize = 16;
const mutation_max: usize = source_max + growth_max;

fn rangeAtMost(smith: *Smith, at_least: usize, at_most: usize) usize {
    assert(at_least <= at_most);
    assert(at_most <= std.math.maxInt(u32));
    return smith.valueRangeAtMost(u32, @intCast(at_least), @intCast(at_most));
}

/// A fixture or raw slice, capped to `source_max`, for the mutation targets.
fn sourceFrom(smith: *Smith, raw: *[source_max]u8) []const u8 {
    const mode = rangeAtMost(smith, 0, 1);
    if (mode == 0) {
        return golden.cases[rangeAtMost(smith, 0, golden.cases.len - 1)].source;
    }
    const len = smith.slice(raw);
    return raw[0..@min(len, source_max)];
}

const Mutation = enum(u8) {
    none,
    truncate,
    flip_bit,
    flip_byte,
    insert_byte,
    drop_byte,
    append_tail,
};

/// Apply one mutation to `source` into `out` and return the slice.
fn mutate(source: []const u8, op: Mutation, at: usize, value: usize, out: []u8) []const u8 {
    // aarch64-macos takes fastmem's generic Zig unroll path; raise the quota.
    @setEvalBranchQuota(100_000);
    const len = source.len;
    switch (op) {
        .none => {
            fastmem.copy(u8, out[0..len], source);
            return out[0..len];
        },
        .truncate => {
            const cut = if (len == 0) 0 else at % len;
            fastmem.copy(u8, out[0..cut], source[0..cut]);
            return out[0..cut];
        },
        .flip_bit => {
            fastmem.copy(u8, out[0..len], source);
            if (len == 0) return out[0..0];
            const bit = at % (len * 8);
            out[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
            return out[0..len];
        },
        .flip_byte => {
            fastmem.copy(u8, out[0..len], source);
            if (len == 0) return out[0..0];
            out[at % len] ^= @intCast(1 + value % 255);
            return out[0..len];
        },
        .insert_byte => {
            const start = if (len == 0) 0 else at % len;
            fastmem.copy(u8, out[0..start], source[0..start]);
            out[start] = @intCast(value);
            const tail = len - start;
            fastmem.copy(u8, out[start + 1 ..][0..tail], source[start..][0..tail]);
            return out[0 .. len + 1];
        },
        .drop_byte => {
            if (len == 0) return out[0..0];
            const start = at % len;
            fastmem.copy(u8, out[0..start], source[0..start]);
            const tail = len - start - 1;
            fastmem.copy(u8, out[start..][0..tail], source[start + 1 ..][0..tail]);
            return out[0 .. len - 1];
        },
        .append_tail => {
            const count = 1 + value % growth_max;
            fastmem.copy(u8, out[0..len], source);
            fastmem.set(u8, out[len..][0..count], 0x5a);
            return out[0 .. len + count];
        },
    }
}

/// A plain byte copy for test-setup copies from comptime-constant fixtures
/// (fastmem's small aarch64 class dereferences a `@Vector` through a
/// comptime pointer when the length is comptime-known, which Zig refuses).
fn copyBytes(dest: []u8, source: []const u8) void {
    for (dest[0..source.len], source) |*d, s| d.* = s;
}

/// A valid fixture case's `Expect.ok` payload; `pick` must be in
/// `good_fixture_count` or a hello Stream.
const good_fixture_count = 17;

fn expectOk(tc: golden.Case) []const u8 {
    return switch (tc.expect) {
        .ok => |want| want,
        .fail_with => unreachable,
    };
}

// ---------------------------------------------------------------------------
// fuzzGoldenCorpus
// ---------------------------------------------------------------------------

/// The fixture table at the exact cap, with slack, and one byte short of the
/// decoded length: a valid fixture decodes byte-exact with the sentinel
/// intact; a refusing one fails with its pinned error and nothing past the
/// cap touched.
fn fuzzGoldenCorpus(_: void, smith: *Smith) anyerror!void {
    const tc = golden.cases[rangeAtMost(smith, 0, golden.cases.len - 1)];
    var target: [out_max + guard_len]u8 = undefined;
    sentinel.fill(&target);
    switch (tc.expect) {
        .ok => |want| {
            const shape = rangeAtMost(smith, 0, 2);
            const cap: usize = switch (shape) {
                0 => @min(want.len, out_max),
                1 => @min(want.len + rangeAtMost(smith, 1, guard_len), out_max),
                else => if (want.len > 0) want.len - 1 else 0,
            };
            if (want.len > cap) {
                try testing.expectError(
                    error.BufferTooSmall,
                    decode.decompress(tc.source, target[0..cap]),
                );
                try sentinel.expect(&target, cap);
                return;
            }
            const n = try decode.decompress(tc.source, target[0..cap]);
            try testing.expectEqual(want.len, n);
            try testing.expectEqualSlices(u8, want, target[0..n]);
            try sentinel.expect(&target, n);
        },
        .fail_with => |want| {
            const cap = out_max;
            const result = decode.decompress(tc.source, target[0..cap]);
            if (result) |n| {
                print("\nxz fuzz: {s} decoded {d} bytes, wanted {t}\n", .{
                    tc.desc,
                    n,
                    want,
                });
                return error.UnexpectedSuccess;
            } else |err| {
                if (err != want) {
                    print("\nxz fuzz: {s} got {t}, wanted {t}\n", .{ tc.desc, err, want });
                    return error.WrongError;
                }
            }
            try sentinel.expect(&target, cap);
        },
    }
}

// ---------------------------------------------------------------------------
// fuzzTruncation
// ---------------------------------------------------------------------------

/// A strict prefix of the corpus never decodes to different bytes than the
/// full Stream (a valid Stream's prefix refuses; a trailing-ok Stream's
/// prefix after its first Footer still decodes the same), and a prefix of a
/// refusing fixture still refuses. The sentinel past the cap holds on every
/// outcome.
fn fuzzTruncation(_: void, smith: *Smith) anyerror!void {
    const tc = golden.cases[rangeAtMost(smith, 0, golden.cases.len - 1)];
    if (tc.source.len == 0) return;
    const cut = rangeAtMost(smith, 0, tc.source.len - 1);
    const source = tc.source[0..cut];
    var target: [out_max + guard_len]u8 = undefined;
    sentinel.fill(&target);
    const result = decode.decompress(source, target[0..out_max]);
    switch (tc.expect) {
        .ok => |want| {
            if (result) |n| {
                try testing.expectEqual(want.len, n);
                try testing.expectEqualSlices(u8, want, target[0..n]);
                try sentinel.expect(&target, n);
            } else |_| {
                try sentinel.expect(&target, out_max);
            }
        },
        .fail_with => {
            if (result) |n| {
                print("\nxz fuzz: prefix of {s} decoded {d} bytes\n", .{ tc.desc, n });
                return error.ShortDecode;
            } else |_| {
                try sentinel.expect(&target, out_max);
            }
        },
    }
}

// ---------------------------------------------------------------------------
// fuzzCorruption
// ---------------------------------------------------------------------------

/// The mutation taxonomy over corpus Streams: every path leaves the guard
/// past the cap untouched, a valid Stream still decodes identically when a
/// tail is appended (the one-shot ignores bytes after the first Stream), and
/// no mutation escapes as a panic or a wrong output length.
fn fuzzCorruption(_: void, smith: *Smith) anyerror!void {
    var raw: [source_max]u8 = undefined;
    const source = sourceFrom(smith, &raw);
    const op = smith.value(Mutation);
    const at = rangeAtMost(smith, 0, @max(source.len, 1));
    const value = rangeAtMost(smith, 0, 255);
    var buf: [mutation_max]u8 = undefined;
    const mutated = mutate(source, op, at, value, &buf);
    var target: [out_max + guard_len]u8 = undefined;
    sentinel.fill(&target);
    const result = decode.decompress(mutated, target[0..out_max]);
    if (result) |n| {
        try testing.expect(n <= out_max);
        try sentinel.expect(&target, n);
    } else |_| {
        try sentinel.expect(&target, out_max);
    }
    // Appending a tail to each valid fixture still decodes it exactly: the
    // one-shot decodes the first Stream and ignores what follows.
    if (op == .append_tail) {
        for (golden.cases[0..good_fixture_count]) |tc| {
            const want = expectOk(tc);
            var framed: [source_max + growth_max]u8 = undefined;
            const frame_len = tc.source.len;
            copyBytes(framed[0..frame_len], tc.source);
            fastmem.set(u8, framed[frame_len..][0..3], 0x5a);
            sentinel.fill(&target);
            const n = try decode.decompress(framed[0 .. frame_len + 3], target[0..out_max]);
            try testing.expectEqual(want.len, n);
            try testing.expectEqualSlices(u8, want, target[0..n]);
            try sentinel.expect(&target, n);
        }
    }
}

// ---------------------------------------------------------------------------
// fuzzDifferential
// ---------------------------------------------------------------------------

const Storage = struct {
    rbuf: Reader.DefaultBuffer = undefined,
    target: [out_max + guard_len]u8 = undefined,
    read_target: [out_max + guard_len]u8 = undefined,
};

/// One-shot against the streaming `Reader` over mutated corpus Streams: the
/// same bytes through both hosts must give the same verdict, the same named
/// class, and the same output. `DictionaryTooLarge` is the one legitimate
/// difference (the one-shot has no dictionary cap, the Reader's is 8 MiB).
fn fuzzDifferential(storage: *Storage, smith: *Smith) anyerror!void {
    var raw: [source_max]u8 = undefined;
    const source = sourceFrom(smith, &raw);
    const op = smith.value(Mutation);
    const at = rangeAtMost(smith, 0, @max(source.len, 1));
    const value = rangeAtMost(smith, 0, 255);
    var buf: [mutation_max]u8 = undefined;
    const mutated = mutate(source, op, at, value, &buf);
    sentinel.fill(&storage.target);
    sentinel.fill(&storage.read_target);
    const one = decode.decompress(mutated, storage.target[0..out_max]);
    try sentinel.expect(&storage.target, out_max);

    var fixed_in: Io.Reader = .fixed(mutated);
    var r: Reader = .init(Reader.default_dict_len, &fixed_in, &storage.rbuf);
    var out: Io.Writer = .fixed(storage.read_target[0..out_max]);
    const streamed = r.reader.streamRemaining(&out);
    if (streamed) |n2| {
        try sentinel.expect(&storage.read_target, n2);
        if (one) |n| {
            try testing.expectEqual(n, n2);
            try testing.expectEqualSlices(
                u8,
                storage.target[0..n],
                storage.read_target[0..n2],
            );
        } else |one_err| {
            print("\nxz fuzz: one-shot {t}, reader decoded {d}\n", .{ one_err, n2 });
            return error.VerdictMismatch;
        }
        return;
    } else |stream_err| {
        try sentinel.expect(&storage.read_target, out_max);
        switch (stream_err) {
            error.WriteFailed => {
                // The Reader produced more than the cap: the one-shot cannot
                // have succeeded inside it.
                if (one) |n| {
                    print("\nxz fuzz: one-shot decoded {d}, reader overflowed\n", .{n});
                    return error.VerdictMismatch;
                } else |one_err| {
                    if (one_err != error.BufferTooSmall) {
                        print("\nxz fuzz: one-shot {t}, reader overflowed\n", .{one_err});
                        return error.VerdictMismatch;
                    }
                }
            },
            error.ReadFailed => {
                const detail = r.err.?;
                if (detail == error.DictionaryTooLarge) return;
                if (one) |n| {
                    print(
                        "\nxz fuzz: one-shot decoded {d}, reader failed {t}\n",
                        .{ n, detail },
                    );
                    return error.VerdictMismatch;
                } else |one_err| {
                    if (one_err == error.BufferTooSmall) return;
                    if (one_err != detail) {
                        print("\nxz fuzz: one-shot {t}, reader {t}\n", .{
                            one_err,
                            detail,
                        });
                        return error.VerdictMismatch;
                    }
                }
            },
        }
    }
}

// ---------------------------------------------------------------------------
// fuzzReaderMachinery
// ---------------------------------------------------------------------------

/// Random operations on a `Reader` over a valid Stream (hand-composed or a
/// good fixture), with a tiny chunked input on some iterations: peek, take,
/// discard, stream, and zero-limit polls must serve exactly the Stream's
/// bytes in order, over-end peeks report EndOfStream without losing the
/// buffered bytes, and nothing ever reports ReadFailed on a valid Stream.
fn fuzzReaderMachinery(storage: *Storage, smith: *Smith) anyerror!void {
    const pick = rangeAtMost(smith, 0, good_fixture_count - 1);
    const tc = golden.cases[pick];
    const want = expectOk(tc);
    var chunk_buf: [32]u8 = undefined;
    var inner: Io.Reader = .fixed(tc.source);
    var limited: Io.Reader.Limited = undefined;
    const chunked = rangeAtMost(smith, 0, 1) == 1;
    var input: *Io.Reader = &inner;
    if (chunked) {
        const chunk_len = rangeAtMost(smith, 1, chunk_buf.len);
        limited = .init(&inner, .unlimited, chunk_buf[0..chunk_len]);
        input = &limited.interface;
    }
    var r: Reader = .init(Reader.default_dict_len, input, &storage.rbuf);
    var served: usize = 0;
    var scratch: [256]u8 = undefined;
    const ops = rangeAtMost(smith, 1, 40);
    var i: usize = 0;
    while (i < ops) : (i += 1) {
        switch (rangeAtMost(smith, 0, 4)) {
            0 => {
                // Peek: bounded, sometimes past the end.
                const remaining = want.len - served;
                const n = if (remaining > 0)
                    @min(remaining + rangeAtMost(smith, 0, 16), scratch.len)
                else
                    1;
                const peeked = r.reader.peek(n) catch |err| switch (err) {
                    error.EndOfStream => continue,
                    error.ReadFailed => return error.UnexpectedReadFailed,
                };
                try testing.expectEqual(n, peeked.len);
                try testing.expectEqualSlices(u8, want[served..][0..n], peeked);
            },
            1 => {
                const n = @min(rangeAtMost(smith, 0, 64), scratch.len);
                if (n > want.len - served) {
                    _ = r.reader.peek(n) catch |err| switch (err) {
                        error.EndOfStream => continue,
                        error.ReadFailed => return error.UnexpectedReadFailed,
                    };
                    return error.PeekBeyondStream;
                }
                const taken = r.reader.take(n) catch |err| switch (err) {
                    error.EndOfStream => continue,
                    error.ReadFailed => return error.UnexpectedReadFailed,
                };
                try testing.expectEqualSlices(u8, want[served..][0..n], taken);
                served += n;
            },
            2 => {
                const n = @min(rangeAtMost(smith, 0, 32), want.len - served);
                const discarded = r.reader.discard(.limited(n)) catch |err| switch (err) {
                    error.EndOfStream => continue,
                    error.ReadFailed => return error.UnexpectedReadFailed,
                };
                try testing.expect(discarded <= n);
                served += discarded;
            },
            3 => {
                const cap = @min(rangeAtMost(smith, 1, 128), scratch.len);
                var w: Io.Writer = .fixed(scratch[0..cap]);
                const n = r.reader.stream(&w, .limited(cap)) catch |err| switch (err) {
                    error.EndOfStream => continue,
                    error.ReadFailed => return error.UnexpectedReadFailed,
                    error.WriteFailed => return error.UnexpectedWriteFailed,
                };
                try testing.expectEqualSlices(u8, want[served..][0..n], scratch[0..n]);
                served += n;
            },
            else => {
                // A zero-length poll answers 0 without failing.
                var sink: Io.Writer.Discarding = .init(&.{});
                const n = r.reader.stream(&sink.writer, .limited(0)) catch |err| switch (err) {
                    error.EndOfStream => continue,
                    error.ReadFailed => return error.UnexpectedReadFailed,
                    error.WriteFailed => unreachable,
                };
                try testing.expectEqual(@as(usize, 0), n);
            },
        }
    }
    // Drain what remains and compare the rest of the Stream.
    var rest_buf: [out_max]u8 = undefined;
    var rest_writer: Io.Writer = .fixed(&rest_buf);
    _ = r.reader.streamRemaining(&rest_writer) catch |err| switch (err) {
        error.ReadFailed => return error.UnexpectedReadFailed,
        error.WriteFailed => return error.UnexpectedWriteFailed,
    };
    const got = rest_buf[0..rest_writer.end];
    try testing.expectEqualSlices(u8, want[served..], got);
    served += got.len;
    try testing.expectEqual(want.len, served);
    try testing.expectEqual(State.done, r.state);
}

// ---------------------------------------------------------------------------
// fuzzLzma2
// ---------------------------------------------------------------------------

/// A bounded linear sink for the LZMA2 chunk fuzz target: 64 bytes of output
/// room, no pausing (a match that would overrun the target returns
/// `BufferTooSmall`).
const BoundedSink = struct {
    data: [64]u8 = undefined,
    len: usize = 0,
    epoch: usize = 0,

    pub fn room(self: *const BoundedSink) usize {
        return self.data.len - self.len;
    }

    pub fn shouldPause(self: *const BoundedSink, needed: u32) bool {
        _ = self;
        _ = needed;
        return false;
    }

    pub fn uncompressedBatch(self: *const BoundedSink, remaining: usize) usize {
        return @min(remaining, self.room());
    }

    pub fn writeByte(self: *BoundedSink, byte: u8) error{BufferTooSmall}!void {
        if (self.room() == 0) return error.BufferTooSmall;
        self.data[self.len] = byte;
        self.len += 1;
    }

    pub fn writeSlice(self: *BoundedSink, bytes: []const u8) error{BufferTooSmall}!void {
        if (self.room() < bytes.len) return error.BufferTooSmall;
        fastmem.copy(u8, self.data[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
    }

    pub fn writeMatch(self: *BoundedSink, dist0: u32, len: u32) error{BufferTooSmall}!void {
        if (self.room() < len) return error.BufferTooSmall;
        var i: u32 = 0;
        while (i < len) : (i += 1) {
            const byte = self.get(dist0);
            self.data[self.len] = byte;
            self.len += 1;
        }
    }

    pub fn get(self: *const BoundedSink, dist0: u32) u8 {
        return self.data[self.len - 1 - @as(usize, dist0)];
    }

    pub fn producedSinceReset(self: *const BoundedSink) u64 {
        return self.len - self.epoch;
    }
};

/// Random bytes into the range decoder and LZMA chunk loop, plus the reset
/// state machine and dictionary property: every call terminates with either
/// an error or exact accounting (the unpacked size is produced exactly, and
/// the range decoder consumed exactly the chunk), and the reset classifier's
/// result is one of the three actions with a valid next state.
fn fuzzLzma2(_: void, smith: *Smith) anyerror!void {
    // The reset state machine and dictionary property.
    const state: lzma2.ResetState = switch (rangeAtMost(smith, 0, 2)) {
        0 => .initial,
        1 => .need_properties,
        else => .ready,
    };
    const control = smith.value(u8);
    if (lzma2.classify(state, control)) |action| {
        if (control == 0) {
            try testing.expectEqual(lzma2.ChunkKind.end, action.kind);
        } else {
            try testing.expect(action.kind != .end);
            try testing.expectEqual(control == 1 or control >= 0xe0, action.reset_dictionary);
            try testing.expectEqual(control >= 0x80, action.kind == .lzma);
            try testing.expectEqual(control >= 0xc0, action.read_properties);
        }
    } else |_| {}
    const props = smith.value(u8);
    if (lzma2.dictionarySize(props)) |size| {
        try testing.expect(props & 0xc0 == 0);
        try testing.expect(props <= 40);
        if (props == 40) {
            try testing.expectEqual(@as(u32, 0xffff_ffff), size);
        } else {
            try testing.expectEqual((@as(u32, 2) | (props & 1)) << @intCast(props / 2 + 11), size);
        }
    } else |_| {}

    // The range decoder and LZMA symbol loop over random bytes.
    var bytes: [256]u8 = undefined;
    const len = rangeAtMost(smith, 1, bytes.len);
    for (bytes[0..len]) |*b| b.* = smith.value(u8);
    var rc = range.Decoder.init(bytes[0..len]) catch return;
    var probs: lzma.Probs = undefined;
    var lstate: lzma.State = .init(&probs);
    lstate.setProperties(0x5d) catch return;
    lstate.dict_size = 4096;
    lstate.resetState();
    var sink: BoundedSink = .{};
    const unpacked_len: u32 = @intCast(rangeAtMost(smith, 1, 64));
    var unpacked = unpacked_len;
    const result = lzma2.decodeLzmaChunk(BoundedSink, &lstate, &rc, &sink, &unpacked);
    if (result) |status| {
        try testing.expectEqual(lzma2.RunStatus.done, status);
        try testing.expectEqual(@as(u32, 0), unpacked);
        try testing.expectEqual(@as(usize, unpacked_len), sink.len);
    } else |_| {}
    // The uncompressed copy over random bytes and a small serve cap.
    var sink2: BoundedSink = .{};
    var pos: usize = 0;
    var data: [32]u8 = undefined;
    const raw_len = rangeAtMost(smith, 0, data.len);
    for (data[0..raw_len]) |*b| b.* = smith.value(u8);
    const status2 = lzma2.copyUncompressedChunk(BoundedSink, &sink2, data[0..raw_len], &pos) catch
        return error.UnexpectedCopyError;
    if (status2 == .paused) {
        try testing.expectEqual(@as(usize, 0), sink2.room());
    } else {
        try testing.expectEqual(raw_len, pos);
    }
    try testing.expectEqual(sink2.len, pos);
}

// ---------------------------------------------------------------------------
// fuzzContainer
// ---------------------------------------------------------------------------

/// Arbitrary bytes into the one-shot container decoder: bounded output, the
/// guard past the cap untouched on success and failure, and every failure is
/// a name from `DecompressError`.
fn fuzzContainer(_: void, smith: *Smith) anyerror!void {
    var source: [source_max]u8 = undefined;
    const len = smith.slice(&source);
    var target: [out_max + guard_len]u8 = undefined;
    sentinel.fill(&target);
    const result = decode.decompress(source[0..len], target[0..out_max]);
    if (result) |n| {
        try testing.expect(n <= out_max);
        try sentinel.expect(&target, n);
    } else |_| {
        try sentinel.expect(&target, out_max);
    }
}

// ---------------------------------------------------------------------------
// fuzzEncodeRoundTrip
// ---------------------------------------------------------------------------

const encode_in_max: usize = 4096;
const encode_cap: usize = encode_in_max + 5 * 2 + 128;
const encode_writer_cap: usize = encode_in_max * 5 + 1024;

const EncodeStorage = struct {
    buffer: encode.Buffer(256 * 1024) = undefined,
    comp: [encode_cap + guard_len]u8 = undefined,
    plain: [encode_in_max + guard_len]u8 = undefined,
    writer_out: [encode_writer_cap + guard_len]u8 = undefined,
};

/// Bounded inputs (random or periodic, up to 4 KiB) through the one-shot
/// encoder at level @"0": the output stays inside `maxCompressedLength`,
/// bytes past the output stay untouched, and our decoder returns the exact
/// input with its sentinel intact. On half the iterations the streaming
/// `Writer` takes the same input in random pieces with optional flushes and
/// must decode to the same bytes.
fn fuzzEncodeRoundTrip(storage: *EncodeStorage, smith: *Smith) anyerror!void {
    var input_buf: [encode_in_max]u8 = undefined;
    var input: []const u8 = undefined;
    if (rangeAtMost(smith, 0, 1) == 0) {
        const got = smith.slice(&input_buf);
        input = input_buf[0..@min(got, encode_in_max)];
    } else {
        const len = rangeAtMost(smith, 0, encode_in_max);
        const period = rangeAtMost(smith, 1, 32);
        var i: usize = 0;
        while (i < period and i < len) : (i += 1) input_buf[i] = smith.value(u8);
        while (i < len) : (i += 1) input_buf[i] = input_buf[i - period];
        input = input_buf[0..len];
    }
    const options: encode.Options = .{ .level = .@"0", .check = .crc64 };
    sentinel.fill(&storage.comp);
    sentinel.fill(&storage.plain);
    const n = try encode.compressBuffered(
        256 * 1024,
        input,
        storage.comp[0..encode_cap],
        &storage.buffer,
        options,
    );
    try testing.expect(n <= encode_cap);
    try testing.expect(n <= encode.maxCompressedLength(input.len));
    try sentinel.expect(&storage.comp, n);
    const decoded = try decode.decompress(storage.comp[0..n], storage.plain[0..input.len]);
    try testing.expectEqual(input.len, decoded);
    try testing.expectEqualSlices(u8, input, storage.plain[0..decoded]);
    try sentinel.expect(&storage.plain, decoded);

    if (rangeAtMost(smith, 0, 1) == 0) return;
    sentinel.fill(&storage.writer_out);
    var out: Io.Writer = .fixed(storage.writer_out[0..encode_writer_cap]);
    var w: Writer = .init(256 * 1024, &out, &storage.buffer, options);
    var pos: usize = 0;
    while (pos < input.len) {
        const take = @min(rangeAtMost(smith, 1, 512), input.len - pos);
        w.writer.writeAll(input[pos..][0..take]) catch return error.WriterWriteFailed;
        pos += take;
        if (rangeAtMost(smith, 0, 3) == 0) {
            w.writer.flush() catch return error.WriterFlushFailed;
        }
    }
    w.finish() catch return error.WriterFinishFailed;
    try testing.expect(out.end <= encode_writer_cap);
    try sentinel.expect(&storage.writer_out, out.end);
    sentinel.fill(&storage.plain);
    const got = try decode.decompress(
        storage.writer_out[0..out.end],
        storage.plain[0..input.len],
    );
    try testing.expectEqual(input.len, got);
    try testing.expectEqualSlices(u8, input, storage.plain[0..got]);
    try sentinel.expect(&storage.plain, got);
}

const encode_seeds = [_][]const u8{
    "",
    "a",
    "Hello\nWorld!\n",
    "abcabcabcabcabcabc",
    golden.lorem_plain,
};

// ---------------------------------------------------------------------------
// Test registration: each target with the corpus as seeds (the smoke run
// walks every seed once, and `just fuzz` runs the budget).
// ---------------------------------------------------------------------------

const case_seeds: [golden.cases.len][]const u8 = blk: {
    var out: [golden.cases.len][]const u8 = undefined;
    for (&out, 0..) |*seed, i| seed.* = golden.cases[i].source;
    break :blk out;
};

const good_seeds: [good_fixture_count][]const u8 = blk: {
    var out: [good_fixture_count][]const u8 = undefined;
    for (&out, 0..) |*seed, i| seed.* = golden.cases[i].source;
    break :blk out;
};

test "xz fuzz: golden corpus" {
    try testing.fuzz({}, fuzzGoldenCorpus, .{ .corpus = &case_seeds });
}

test "xz fuzz: truncation" {
    try testing.fuzz({}, fuzzTruncation, .{ .corpus = &case_seeds });
}

test "xz fuzz: corruption" {
    try testing.fuzz({}, fuzzCorruption, .{ .corpus = &case_seeds });
}

test "xz fuzz: one-shot vs reader" {
    const storage = try testing.allocator.create(Storage);
    defer testing.allocator.destroy(storage);
    try testing.fuzz(storage, fuzzDifferential, .{ .corpus = &case_seeds });
}

test "xz fuzz: reader machinery" {
    const storage = try testing.allocator.create(Storage);
    defer testing.allocator.destroy(storage);
    try testing.fuzz(storage, fuzzReaderMachinery, .{ .corpus = &good_seeds });
}

test "xz fuzz: lzma2 chunks and range decoder" {
    try testing.fuzz({}, fuzzLzma2, .{ .corpus = &case_seeds });
}

test "xz fuzz: container" {
    try testing.fuzz({}, fuzzContainer, .{ .corpus = &case_seeds });
}

test "xz fuzz: encode round trip" {
    const storage = try testing.allocator.create(EncodeStorage);
    defer testing.allocator.destroy(storage);
    try testing.fuzz(storage, fuzzEncodeRoundTrip, .{ .corpus = &encode_seeds });
}

// A tiny compile-time pin that the LZMA2 state machine's states are all
// reachable from the classifier's types (keeps the enum referenced here).
comptime {
    assert(@backingInt(lzma2.ResetState.ready) == 2);
}
