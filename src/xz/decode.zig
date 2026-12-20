//! xz.decode: the one-shot `.xz` Stream decoder, `decompress`, and its error
//! set.
//!
//! `decompress` decodes the first Stream into the caller's `target` and
//! ignores whatever follows it. `target` is both the output cap and the LZMA
//! sliding window: a match reads its bytes straight from `target`, so no
//! separate dictionary buffer is needed (the LZMA specification's "decode
//! full stream to one output buffer" shape). The shared engine in `frame.zig`
//! owns the Stream Header, Blocks, Index, and Footer; this file supplies the
//! one-shot host (`OneShotIo`).
//!
//! Format: docs/specs/xz-file-format.txt and
//! docs/specs/lzma-specification.txt.

const std = @import("std");
const assert = std.debug.assert;
const print = std.debug.print;
const mem = std.mem;
const testing = std.testing;

const fastmem = @import("fastmem");

const internal = @import("../internal/root.zig");
const sentinel = internal.sentinel;
const check = @import("check.zig");
const frame = @import("frame.zig");
const golden = @import("golden.zig");
const lzma = @import("lzma.zig");

/// The errors `decompress` can return: the container, LZMA2, and LZMA error
/// vocabulary plus `BufferTooSmall` when the decoded Stream does not fit
/// `target`. The reader-only names (`DictionaryTooLarge`, `StreamTooLong`,
/// `ReadFailed`, `EndOfStream`) are not in this set; the comptime check
/// below keeps this list and `frame.Error` in step.
pub const DecompressError = error{
    BufferTooSmall,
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
};

comptime {
    // The one-shot set is `frame.Error` minus the four reader-only names,
    // name for name. Adding or removing an error in either layer fails the
    // build here.
    @setEvalBranchQuota(100_000);
    const omitted = [_][]const u8{
        "DictionaryTooLarge",
        "StreamTooLong",
        "ReadFailed",
        "EndOfStream",
    };
    const full = @typeInfo(frame.Error).error_set.error_names.?;
    const mine = @typeInfo(DecompressError).error_set.error_names.?;
    assert(mine.len == full.len - omitted.len);
    for (full) |want| {
        var in_mine = false;
        for (mine) |entry| {
            if (mem.eql(u8, entry, want)) in_mine = true;
        }
        var in_omitted = false;
        for (omitted) |entry| {
            if (mem.eql(u8, entry, want)) in_omitted = true;
        }
        assert(in_mine != in_omitted);
    }
}

/// The one-shot host: the input slice and `target` as the linear history
/// window. Every write folds the Block Check and checks the target cap
/// before touching memory past it.
const OneShotIo = struct {
    source: []const u8,
    pos: usize,
    target: []u8,
    out_pos: usize,
    epoch_start: usize,
    last_start: usize,
    check: check.State,

    pub fn readByte(self: *OneShotIo) error{Truncated}!u8 {
        if (self.pos == self.source.len) return error.Truncated;
        const byte = self.source[self.pos];
        self.pos += 1;
        return byte;
    }

    pub fn readExact(self: *OneShotIo, dest: []u8) error{Truncated}!void {
        if (self.source.len - self.pos < dest.len) return error.Truncated;
        fastmem.copy(u8, dest, self.source[self.pos..][0..dest.len]);
        self.pos += dest.len;
    }

    pub fn takeChunk(self: *OneShotIo, len: u32) error{Truncated}![]const u8 {
        const count: usize = len;
        if (self.source.len - self.pos < count) return error.Truncated;
        const data = self.source[self.pos..][0..count];
        self.pos += count;
        return data;
    }

    pub fn room(self: *const OneShotIo) usize {
        return self.target.len - self.out_pos;
    }

    pub fn shouldPause(self: *const OneShotIo, needed: u32) bool {
        _ = self;
        _ = needed;
        return false;
    }

    pub fn uncompressedBatch(self: *const OneShotIo, remaining: usize) usize {
        _ = self;
        return remaining;
    }

    pub fn writeByte(self: *OneShotIo, byte: u8) error{BufferTooSmall}!void {
        if (self.out_pos == self.target.len) return error.BufferTooSmall;
        self.last_start = self.out_pos;
        self.target[self.out_pos] = byte;
        self.out_pos += 1;
        self.check.update(self.target[self.last_start..self.out_pos]);
    }

    pub fn writeSlice(self: *OneShotIo, bytes: []const u8) error{BufferTooSmall}!void {
        if (self.target.len - self.out_pos < bytes.len) return error.BufferTooSmall;
        self.last_start = self.out_pos;
        fastmem.copy(u8, self.target[self.out_pos..][0..bytes.len], bytes);
        self.out_pos += bytes.len;
        self.check.update(self.target[self.last_start..self.out_pos]);
    }

    pub fn writeMatch(self: *OneShotIo, dist0: u32, len: u32) error{BufferTooSmall}!void {
        const count: usize = len;
        if (self.target.len - self.out_pos < count) return error.BufferTooSmall;
        self.last_start = self.out_pos;
        const period: usize = @as(usize, dist0) + 1;
        assert(period <= self.out_pos);
        const dst = self.target[self.out_pos..][0..count];
        const first = @min(count, period);
        fastmem.copy(u8, dst[0..first], self.target[self.out_pos - period ..][0..first]);
        var filled = first;
        while (filled < count) {
            // The sequence repeats with period `period`, and `filled` is a
            // multiple of it until the final partial copy, so a prefix copy
            // from `dst[0..n]` yields the next bytes.
            const n = @min(count - filled, filled);
            fastmem.copy(u8, dst[filled..][0..n], dst[0..n]);
            filled += n;
        }
        self.out_pos += count;
        self.check.update(dst);
    }

    pub fn get(self: *const OneShotIo, dist0: u32) u8 {
        return self.target[self.out_pos - 1 - @as(usize, dist0)];
    }

    pub fn producedSinceReset(self: *const OneShotIo) u64 {
        return self.out_pos - self.epoch_start;
    }

    pub fn total(self: *const OneShotIo) u64 {
        return self.out_pos;
    }

    pub fn resetDictionary(self: *OneShotIo) void {
        self.epoch_start = self.out_pos;
    }

    pub fn beginBlock(self: *OneShotIo, kind: check.Kind) void {
        self.check = check.State.init(kind);
    }

    pub fn checkMatches(self: *const OneShotIo, stored: []const u8) bool {
        return self.check.matches(stored);
    }
};

/// Decode the first `.xz` Stream in `source` into `target` and return the
/// decoded length. `target` is a cap, not a size hint: a Stream that decodes
/// to more than `target.len` bytes returns `error.BufferTooSmall` before the
/// overflowing write, and `target` is also the history window the LZMA core
/// reads matches from, so no separate dictionary buffer is needed.
///
/// The Stream Header, every Block Header, Block Check, Index, and Stream
/// Footer are verified; see `DecompressError` for the named failures. After
/// an error the contents of `target` are unspecified. Bytes after the first
/// Stream's Footer are ignored and the Stream boundary is not reported, so
/// use `Reader` where the boundary matters (concatenated Streams, Stream
/// Padding). An empty `source` is `error.Truncated`.
///
/// Allocates nothing. The stack holds the LZMA probability tables (about
/// 28 KiB) and a 1 KiB Block Header buffer.
pub fn decompress(source: []const u8, target: []u8) DecompressError!usize {
    var probs: lzma.Probs = undefined;
    var engine = frame.Decoder(OneShotIo).init(.{
        .source = source,
        .pos = 0,
        .target = target,
        .out_pos = 0,
        .epoch_start = 0,
        .last_start = 0,
        .check = check.State.init(.none),
    }, &probs, null);
    while (true) {
        _ = engine.fill() catch |err| switch (err) {
            error.EndOfStream => break,
            error.DictionaryTooLarge, error.StreamTooLong, error.ReadFailed => unreachable,
            else => |e| return e,
        };
    }
    return engine.io.out_pos;
}

// ---------------------------------------------------------------------------
// Tests. Spec: docs/specs/xz-file-format.txt (§1.2 VLIs, §2 Streams, §2.1
// Stream, §2.1.1 Stream Header, §2.1.2 Stream Footer, §2.2 Stream Padding,
// §3 Block, §3.1 Block Header, §3.3 Block Padding, §3.4 Check, §4 Index,
// §5.3.1 LZMA2). Every decode is sentinel-checked: the target is pre-filled
// and the bytes past the decoded length must be untouched. The golden
// vectors are in golden.zig.
// ---------------------------------------------------------------------------

/// Decode `source` into a sentinel-filled target with `target` sliced to
/// `cap`, and expect `want` bytes of `expected`. Returns the comparison
/// through the testing assertions.
fn expectDecode(source: []const u8, cap: usize, expected: []const u8) !void {
    var storage: [1024 + @as(usize, sentinel.len)]u8 = undefined;
    const target = storage[0..cap];
    sentinel.fill(target);
    const n = try decompress(source, target);
    try testing.expectEqual(expected.len, n);
    try testing.expectEqualSlices(u8, expected, target[0..n]);
    try sentinel.expect(target, n);
}

test "decode: the empty Stream decodes to zero bytes, all four checks" {
    // xz-file-format.txt §2.1 — the 32-byte zero-Block Stream for each Check
    // (xz CLI `xz --check=... -c </dev/null` byte for byte): Stream Header
    // (magic, flags, CRC32), empty Index (indicator 0, count 0, two padding
    // zeros, CRC32), Stream Footer (CRC32, Backward Size 1, flags, YZ).
    for (golden.empty_streams) |case| {
        try expectDecode(case.source, 0, "");
        try expectDecode(case.source, 64, "");
    }
}

test "decode: the hello Stream decodes, every Check and the Check field" {
    // xz-file-format.txt §3.4 — the "Hello\nWorld!\n" Stream (one
    // uncompressed LZMA2 chunk, §5.3.1) for each Check; the Check values are
    // the ones pinned in check.zig.
    for (golden.hello_streams) |case| {
        try expectDecode(case.source, 64, golden.hello_plain);
    }
    // A flipped Check byte is WrongChecksum; a target one byte short is
    // BufferTooSmall with the sentinel past the cap untouched.
    const hello_crc32 = golden.hello_streams[1].source;
    var bad: [128]u8 = undefined;
    copyTest(bad[0..hello_crc32.len], hello_crc32);
    bad[44] ^= 0x01; // the Check field after the block payload and padding
    var bad_target: [64]u8 = undefined;
    try testing.expectError(error.WrongChecksum, decompress(bad[0..hello_crc32.len], &bad_target));
    var storage: [64 + @as(usize, sentinel.len)]u8 = undefined;
    sentinel.fill(&storage);
    try testing.expectError(
        error.BufferTooSmall,
        decompress(hello_crc32, storage[0 .. golden.hello_plain.len - 1]),
    );
    try sentinel.expect(&storage, golden.hello_plain.len - 1);
}

/// A test copy that does not inline fastmem over a comptime-constant source
/// (fastmem's small aarch64 class loads a `@Vector` through a comptime
/// pointer, which Zig refuses to evaluate at comptime).
fn copyTest(dest: []u8, source: []const u8) void {
    for (dest[0..source.len], source) |*d, s| d.* = s;
}

test "decode: empty input is Truncated, trailing bytes are ignored" {
    // §2 — a standalone file has one or more Streams; zero bytes began none.
    var storage: [256]u8 = undefined;
    try testing.expectError(error.Truncated, decompress("", &storage));
    try testing.expectError(
        error.Truncated,
        decompress(golden.empty_streams[0].source[0..5], &storage),
    );
    // Trailing bytes after the first Stream's Footer are ignored (decompress
    // decodes the first Stream only), including a whole second Stream.
    const empty_source = golden.empty_streams[1].source;
    var concat: [golden.empty_streams[1].source.len * 2]u8 = undefined;
    copyTest(concat[0..empty_source.len], empty_source);
    copyTest(concat[empty_source.len..], empty_source);
    try expectDecode(&concat, 0, "");
    // Garbage after the Footer is ignored too.
    var garbage: [golden.empty_streams[1].source.len + 3]u8 = undefined;
    copyTest(garbage[0..empty_source.len], empty_source);
    garbage[empty_source.len..].* = "abc".*;
    try expectDecode(&garbage, 0, "");
}

test "decode: the golden table, one-shot" {
    for (golden.cases) |tc| {
        switch (tc.expect) {
            .ok => |want| {
                var target: [700 + @as(usize, sentinel.len)]u8 = undefined;
                sentinel.fill(&target);
                const n = decompress(tc.source, &target) catch |err| {
                    print("\nFAIL ({s}): {s}\n", .{ tc.desc, @errorName(err) });
                    return err;
                };
                try testing.expectEqual(want.len, n);
                try testing.expectEqualSlices(u8, want, target[0..n]);
                try sentinel.expect(&target, n);
            },
            .fail_with => |want| {
                var target: [700 + @as(usize, sentinel.len)]u8 = undefined;
                sentinel.fill(&target);
                const result = decompress(tc.source, &target);
                if (result) |n| {
                    print("\nFAIL ({s}): decoded {d} bytes, wanted {t}\n", .{
                        tc.desc,
                        n,
                        want,
                    });
                    return error.TestUnexpectedResult;
                } else |err| {
                    if (err != want) {
                        print("\nFAIL ({s}): got {t}, wanted {t}\n", .{
                            tc.desc,
                            err,
                            want,
                        });
                        return error.TestUnexpectedError;
                    }
                }
                // Nothing past the target cap was written, pass or fail.
                try sentinel.expect(&target, target.len);
            },
        }
    }
}
