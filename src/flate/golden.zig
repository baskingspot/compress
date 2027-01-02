//! Golden fixtures for the flate tests: stream vectors ported from golang/go
//! (BSD-3-Clause; attribution in THIRD_PARTY.md), RFC 1951's micro-examples,
//! and the helpers every layer's tests share (`checkDecode`, `makeShape`,
//! `expectFinalEmptyBlock`, `TestChecksum`). `decode.zig` owns the decoder;
//! this file owns the reference vectors it is judged against.
//!
//! Sources:
//!   - `flate_test.go` `TestStreams` (28 hex vectors) and `TestTruncatedStreams`
//!   - `inflate_test.go` `TestReaderTruncated` (10 vectors)
//!   - `deflate_test.go` `deflateTests` (15 rows, as decode goldens)
//!   - `testdata/huffman-*` `.in`/`.golden` pairs (9)
//!   - hand-built micro-streams checked against python3's zlib
//!     (`docs/slop/research/flate-notes.md` §3.2), RFC 1951 §3.2.3/§3.2.4/§3.2.7
//!     examples, and three raw streams from Zig std
//!
//! Every decode here is checked with the sentinel overrun rule (`checkDecode`).

const std = @import("std");
const assert = std.debug.assert;
const print = std.debug.print;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const fastmem = @import("fastmem");
const fixtures = @import("fixtures");

const internal = @import("../internal/root.zig");
const sentinel = internal.sentinel;
const repeat = @import("../repeat.zig");
const Checksum = @import("Checksum.zig");
const decode = @import("decode.zig");
const decompress = decode.decompress;
const DecompressError = decode.DecompressError;

/// Comptime hex decoding, so the ported vectors keep golang/go's own hexstring
/// spelling instead of a byte-list transcription.
fn hex(comptime text: []const u8) [text.len / 2]u8 {
    @setEvalBranchQuota(100_000);
    comptime assert(text.len % 2 == 0);
    var bytes: [text.len / 2]u8 = undefined;
    for (&bytes, 0..) |*b, i| {
        b.* = std.fmt.parseInt(u8, text[i * 2 ..][0..2], 16) catch unreachable;
    }
    return bytes;
}

/// What a golden stream must do.
pub const Expect = union(enum) {
    /// Decode to exactly these bytes.
    ok: []const u8,
    /// Reject the stream with any `DecompressError`.
    fail,
    /// Reject the stream with this specific error. Used where this decoder's
    /// rules pin the error; the other rejected rows only have to fail, as in
    /// Go's own test.
    fail_with: DecompressError,
};

/// One `TestStreams` vector: Go's `desc`, `stream`, and `want`.
pub const StreamCase = struct {
    desc: []const u8,
    source: []const u8,
    expect: Expect,
};

/// One `TestReaderTruncated` vector: a truncated stream and the bytes the
/// decoder must have produced before it failed.
pub const TruncatedCase = struct {
    source: []const u8,
    partial: []const u8,
};

/// One `deflateTests` row, as a decode golden.
pub const DeflateCase = struct {
    /// Go's `out`: a complete raw deflate stream.
    source: []const u8,
    /// Go's `in`: what it decodes to.
    want: []const u8,
};

/// One micro-example: a stream and the bytes it decodes to.
pub const MicroCase = struct {
    desc: []const u8,
    source: []const u8,
    want: []const u8,
};

/// One `testdata/huffman-*` pair.
pub const HuffmanFixture = struct {
    name: []const u8,
    /// The uncompressed input (`.in`).
    input: []const u8,
    /// Go's `writeBlockHuff(false, ...)` output (`.golden`): a single
    /// Huffman/stored block with BFINAL clear, so verbatim it is a truncated
    /// stream.
    golden: []const u8,
};

/// Check that `source` decodes to `want`, with the sentinel overrun rule
/// enforced. `target` is scratch and must be at least `want.len` long. It is
/// sentinel-filled and `source` is decoded into it twice: first into exactly
/// `want.len` bytes, so any write past the decoded length is an out-of-bounds
/// write, then into all of `target`, where the bytes past the decoded length
/// must still hold their sentinels. Public so every layer's round-trip test
/// checks its decode the same way.
pub fn checkDecode(target: []u8, source: []const u8, want: []const u8) !void {
    return checkDecodeDict(target, source, null, want);
}

/// `checkDecode` with a preset dictionary supplied (`§3.2.3`): the stream must
/// decode to `want` against `dict`, at the exact cap and with slack, both
/// sentinel-checked.
pub fn checkDecodeDict(
    target: []u8,
    source: []const u8,
    dict: ?[]const u8,
    want: []const u8,
) !void {
    try testing.expect(want.len <= target.len);

    sentinel.fill(target);
    const exact = try decompress(source, target[0..want.len], dict);
    try testing.expectEqual(want.len, exact);
    try testing.expectEqualSlices(u8, want, target[0..exact]);

    sentinel.fill(target);
    const n = try decompress(source, target, dict);
    try testing.expectEqualSlices(u8, want, target[0..n]);
    try sentinel.expect(target, n);
}

fn checkStreamCase(target: []u8, tc: StreamCase) !void {
    sentinel.fill(target);
    const result = decompress(tc.source, target, null);
    switch (tc.expect) {
        .ok => |want| {
            const n = result catch |err| {
                print("\nFAIL ({s}): {s}\n", .{ tc.desc, @errorName(err) });
                return err;
            };
            try testing.expectEqualSlices(u8, want, target[0..n]);
            try sentinel.expect(target, n);
        },
        .fail => if (result) |n| {
            print("\nFAIL ({s}): expected a decode error, got {d} bytes\n", .{ tc.desc, n });
            return error.TestUnexpectedResult;
        } else |_| {},
        .fail_with => |want_err| {
            if (result) |n| {
                print("\nFAIL ({s}): expected {s}, decoded {d} bytes\n", .{
                    tc.desc, @errorName(want_err), n,
                });
                return error.TestUnexpectedResult;
            } else |err| {
                if (err != want_err) {
                    print("\nFAIL ({s}): {s}, want {s}\n", .{
                        tc.desc, @errorName(err), @errorName(want_err),
                    });
                    return err;
                }
            }
        },
    }
}

/// golang/go `flate_test.go` `TestStreams`, ported verbatim (BSD-3-Clause;
/// THIRD_PARTY.md). The hex strings are Go's own. `.expect` is what the
/// stream must do here: a rejected stream names the specific error where this
/// decoder pins one (the degenerate-tree and alphabet-cap corners, where the
/// RFC is silent or looser), and uses plain `.fail` where any
/// `DecompressError` is acceptable (Go asserts only that the stream is
/// rejected).
pub const stream_cases: [28]StreamCase = .{
    .{
        .desc = "degenerate HCLenTree",
        .source = &hex("05e0010000000000100000000000000000000000000000000000000000000000" ++
            "00000000000000000004"),
        .expect = .{ .fail_with = error.InvalidCode },
    },
    .{
        .desc = "complete HCLenTree, empty HLitTree, empty HDistTree",
        .source = &hex("05e0010400000000000000000000000000000000000000000000000000000000" ++
            "00000000000000000010"),
        .expect = .{ .fail_with = error.MissingEndOfBlockCode },
    },
    .{
        .desc = "empty HCLenTree",
        .source = &hex("05e0010000000000000000000000000000000000000000000000000000000000" ++
            "00000000000000000010"),
        .expect = .{ .fail_with = error.InvalidDynamicBlockHeader },
    },
    .{
        .desc = "complete HCLenTree, complete HLitTree, empty HDistTree, use missing HDist symbol",
        .source = &hex("000100feff000de0010400000000100000000000000000000000000000000000" ++
            "0000000000000000000000000000002c"),
        .expect = .{ .fail_with = error.InvalidCode },
    },
    .{
        .desc = "complete HCLenTree, complete HLitTree, degenerate HDistTree, use" ++
            "missing HDist symbol",
        .source = &hex("000100feff000de0010000000000000000000000000000000000000000000000" ++
            "00000000000000000610000000004070"),
        .expect = .{ .fail_with = error.InvalidDynamicBlockHeader },
    },
    .{
        .desc = "complete HCLenTree, empty HLitTree, empty HDistTree",
        .source = &hex("05e0010400000000100400000000000000000000000000000000000000000000" ++
            "0000000000000000000000000008"),
        .expect = .{ .fail_with = error.MissingEndOfBlockCode },
    },
    .{
        .desc = "complete HCLenTree, empty HLitTree, degenerate HDistTree",
        .source = &hex("05e0010400000000100400000000000000000000000000000000000000000000" ++
            "0000000000000000000800000008"),
        .expect = .{ .fail_with = error.MissingEndOfBlockCode },
    },
    .{
        .desc = "complete HCLenTree, degenerate HLitTree, degenerate HDistTree, use" ++
            "missing HLit symbol",
        .source = &hex("05e0010400000000100000000000000000000000000000000000000000000000" ++
            "0000000000000000001c"),
        .expect = .{ .fail_with = error.InvalidCode },
    },
    .{
        .desc = "complete HCLenTree, complete HLitTree, too large HDistTree",
        .source = &hex("edff870500000000200400000000000000000000000000000000000000000000" ++
            "000000000000000000080000000000000004"),
        .expect = .{ .fail_with = error.InvalidDynamicBlockHeader },
    },
    .{
        .desc = "complete HCLenTree, complete HLitTree, empty HDistTree, excessive repeater code",
        .source = &hex("edfd870500000000200400000000000000000000000000000000000000000000" ++
            "000000000000000000e8b100"),
        .expect = .{ .fail_with = error.InvalidDynamicBlockHeader },
    },
    .{
        .desc = "complete HCLenTree, complete HLitTree, empty HDistTree of normal length 30",
        .source = &hex("05fd01240000000000f8ffffffffffffffffffffffffffffffffffffffffffff" ++
            "ffffffffffffffffff07000000fe01"),
        .expect = .{ .ok = &hex("") },
    },
    .{
        .desc = "complete HCLenTree, complete HLitTree, empty HDistTree of excessive length 31",
        .source = &hex("05fe01240000000000f8ffffffffffffffffffffffffffffffffffffffffffff" ++
            "ffffffffffffffffff07000000fc03"),
        .expect = .{ .fail_with = error.InvalidDynamicBlockHeader },
    },
    .{
        .desc = "complete HCLenTree, over-subscribed HLitTree, empty HDistTree",
        .source = &hex("05e001240000000000fcffffffffffffffffffffffffffffffffffffffffffff" ++
            "ffffffffffffffffff07f00f"),
        .expect = .{ .fail_with = error.OversubscribedHuffmanTree },
    },
    .{
        .desc = "complete HCLenTree, under-subscribed HLitTree, empty HDistTree",
        .source = &hex("05e001240000000000fcffffffffffffffffffffffffffffffffffffffffffff" ++
            "fffffffffcffffffff07f00f"),
        .expect = .{ .fail_with = error.IncompleteHuffmanTree },
    },
    .{
        .desc = "complete HCLenTree, complete HLitTree with single code, empty HDistTree",
        .source = &hex("05e001240000000000f8ffffffffffffffffffffffffffffffffffffffffffff" ++
            "ffffffffffffffffff07f00f"),
        .expect = .{ .ok = &hex("01") },
    },
    .{
        .desc = "complete HCLenTree, complete HLitTree with multiple codes, empty HDistTree",
        .source = &hex("05e301240000000000f8ffffffffffffffffffffffffffffffffffffffffffff" ++
            "ffffffffffffffffff07807f"),
        .expect = .{ .ok = &hex("01") },
    },
    .{
        .desc = "complete HCLenTree, complete HLitTree, degenerate HDistTree, use valid" ++
            "HDist symbol",
        .source = &hex("000100feff000de0010400000000100000000000000000000000000000000000" ++
            "0000000000000000000000000000003c"),
        .expect = .{ .ok = &hex("00000000") },
    },
    .{
        .desc = "complete HCLenTree, degenerate HLitTree, degenerate HDistTree",
        .source = &hex("05e0010400000000100000000000000000000000000000000000000000000000" ++
            "0000000000000000000c"),
        .expect = .{ .ok = &hex("") },
    },
    .{
        .desc = "complete HCLenTree, degenerate HLitTree, empty HDistTree",
        .source = &hex("05e0010400000000100000000000000000000000000000000000000000000000" ++
            "00000000000000000004"),
        .expect = .{ .ok = &hex("") },
    },
    .{
        .desc = "complete HCLenTree, complete HLitTree, empty HDistTree, spanning repeater code",
        .source = &hex("edfd870500000000200400000000000000000000000000000000000000000000" ++
            "000000000000000000e8b000"),
        .expect = .{ .ok = &hex("") },
    },
    .{
        .desc = "complete HCLenTree with length codes, complete HLitTree, empty HDistTree",
        .source = &hex("ede0010400000000100000000000000000000000000000000000000000000000" ++
            "0000000000000000000400004000"),
        .expect = .{ .ok = &hex("") },
    },
    .{
        .desc = "complete HCLenTree, complete HLitTree, degenerate HDistTree, use valid" ++
            "HLit symbol 284 with count 31",
        .source = &hex("000100feff00ede0010400000000100000000000000000000000000000000000" ++
            "000000000000000000000000000000040000407f00"),
        .expect = .{ .ok = &hex("000000000000000000000000000000000000000000000000000000000000" ++
            "000000000000000000000000000000000000000000000000000000000000" ++
            "000000000000000000000000000000000000000000000000000000000000" ++
            "000000000000000000000000000000000000000000000000000000000000" ++
            "000000000000000000000000000000000000000000000000000000000000" ++
            "000000000000000000000000000000000000000000000000000000000000" ++
            "000000000000000000000000000000000000000000000000000000000000" ++
            "000000000000000000000000000000000000000000000000000000000000" ++
            "00000000000000000000000000000000000000") },
    },
    .{
        .desc = "complete HCLenTree, complete HLitTree, degenerate HDistTree, use valid" ++
            "HLit and HDist symbols",
        .source = &hex("0cc2010d00000082b0ac4aff0eb07d27060000ffff"),
        .expect = .{ .ok = &hex("616263616263") },
    },
    .{
        .desc = "fixed block, use reserved symbol 287",
        .source = &hex("33180700"),
        .expect = .{ .fail_with = error.InvalidCode },
    },
    .{
        .desc = "raw block",
        .source = &hex("010100feff11"),
        .expect = .{ .ok = &hex("11") },
    },
    .{
        .desc = "issue 10426 - over-subscribed HCLenTree causes a hang",
        .source = &hex("344c4a4e494d4b070000ff2e2eff2e2e2e2e2eff"),
        .expect = .{ .fail_with = error.OversubscribedHuffmanTree },
    },
    .{
        .desc = "issue 11030 - empty HDistTree unexpectedly leads to error",
        .source = &hex("05c0070600000080400fff37a0ca"),
        .expect = .{ .ok = &hex("") },
    },
    .{
        .desc = "issue 11033 - empty HDistTree unexpectedly leads to error",
        .source = &hex("050fb109c020cca5d017dcbca044881ee1034ec149c8980bbc413c2ab35be9dc" ++
            "b1473449922449922411202306ee97b0383a521b4ffdcf3217f9f7d3adb701"),
        .expect = .{ .ok = &hex("3130303634342068652e706870005d05355f7ed957ff084a90925d19e3eb" ++
            "c6d0c6d7") },
    },
};
/// golang/go `deflate_test.go` `deflateTests`, ported as *decode* goldens
/// (BSD-3-Clause; THIRD_PARTY.md): every `source` (Go's `out`) is a valid
/// stream that must decode to `want` (Go's `in`). As encoder goldens they
/// assert Go's heuristics and do not port — deflate mandates no canonical
/// compressed form. The level comments are Go's own, kept for provenance.
pub const deflate_cases: [15]DeflateCase = .{
    // Go level: []byte{}, 0, []byte{
    .{ .source = &hex("0300"), .want = &hex("") },
    // Go level: BestCompression, []byte{
    .{ .source = &hex("12040c00"), .want = &hex("11") },
    // Go level: BestCompression, []byte{
    .{ .source = &hex("12040c00"), .want = &hex("11") },
    // Go level: BestCompression, []byte{
    .{ .source = &hex("12040c00"), .want = &hex("11") },
    // Go level: 0, []byte{
    .{ .source = &hex("000100feff110300"), .want = &hex("11") },
    // Go level: 0, []byte{
    .{ .source = &hex("000200fdff11120300"), .want = &hex("1112") },
    // Go level: 0,[]byte{
    .{ .source = &hex("000800f7ff11111111111111110300"), .want = &hex("1111111111111111") },
    // Go level: []byte{}, 1, []byte{
    .{ .source = &hex("0300"), .want = &hex("") },
    // Go level: BestCompression, []byte{
    .{ .source = &hex("12040c00"), .want = &hex("11") },
    // Go level: BestCompression, []byte{
    .{ .source = &hex("1214020c00"), .want = &hex("1112") },
    // Go level: BestCompression, []byte{
    .{ .source = &hex("128401c000"), .want = &hex("111111111111111111") },
    // Go level: []byte{}, 9, []byte{
    .{ .source = &hex("0300"), .want = &hex("") },
    // Go level: 9, []byte{
    .{ .source = &hex("12040c00"), .want = &hex("11") },
    // Go level: 9, []byte{
    .{ .source = &hex("1214020c00"), .want = &hex("1112") },
    // Go level: 9, []byte{
    .{ .source = &hex("128401c000"), .want = &hex("111111111111111111") },
};
/// golang/go `inflate_test.go` `TestReaderTruncated`, ported verbatim
/// (BSD-3-Clause; THIRD_PARTY.md). Every vector is a truncated stream: the
/// decoder must return `error.Truncated` and must have produced exactly
/// `partial` bytes by then (Go asserts the same partial output).
pub const truncated_cases: [10]TruncatedCase = .{
    .{
        .source = &hex("00"),
        .partial = &hex(""),
    },
    .{
        .source = &hex("000c"),
        .partial = &hex(""),
    },
    .{
        .source = &hex("000c00"),
        .partial = &hex(""),
    },
    .{
        .source = &hex("000c00f3ff"),
        .partial = &hex(""),
    },
    .{
        .source = &hex("000c00f3ff68656c6c6f"),
        .partial = &hex("68656c6c6f"),
    },
    .{
        .source = &hex("000c00f3ff68656c6c6f2c20776f726c64"),
        .partial = &hex("68656c6c6f2c20776f726c64"),
    },
    .{
        .source = &hex("02"),
        .partial = &hex(""),
    },
    .{
        .source = &hex("f248cd"),
        .partial = &hex("4865"),
    },
    .{
        .source = &hex("f248cd993061c28409"),
        .partial = &hex("48656c9090909090"),
    },
    .{
        .source = &hex("f248cd993061c2840900"),
        .partial = &hex("48656c9090909090"),
    },
};

/// `TestTruncatedStreams`' two-block stream (a stored block with its payload,
/// then a final empty stored block). Every strict prefix must return
/// `error.Truncated`; Go asserts `io.ErrUnexpectedEOF` for all of them.
pub const truncated_streams_data = "\x00\x0c\x00\xf3\xffhello, world\x01\x00\x00\xff\xff";

/// Hand-built micro-streams (`docs/slop/research/flate-notes.md` §3.2, checked
/// against python3's zlib), RFC 1951's own micro-examples, and three raw
/// streams from Zig std. The first two groups pin the byte-level packing
/// rules:
///   - "fixed Huffman: literal 'A', match length 20 at distance 1" decodes to
///     21 bytes of 'A'; the same stream with the length code's two extra bits
///     read MSB-first would be 22 bytes, so the pair pins the extra-bit order
///     (extra bits pack LSB-of-value first).
///   - "70 literals 'A', then length 3 at distance 67": distance code 12's
///     extra bits are 2 (65 + 2 = 67); read MSB-first they would be 73, past
///     the 70-byte history, which zlib rejects. The clean decode pins the
///     distance extra-bit order independently.
///   - RFC 1951 §3.2.3's <length = 5, distance = 2> overlap example.
///   - RFC 1951 §3.2.4: a fixed block followed by a stored block whose header
///     sits at a non-byte offset, so the stored block's alignment path runs.
///   - RFC 1951 §3.2.7: a dynamic header whose code lengths are carried by
///     repeat code 16 ("repeat the previous code length 3-6 times") and
///     zero-run codes 17/18, with a single 1-bit distance code ("it is encoded
///     using one bit, not zero bits").
pub const micro_cases: [9]MicroCase = .{
    .{
        .desc = "flate-notes §3.2 stream 1: literal 'A' + <length 20, distance 1>",
        .source = &hex("73c40600"),
        .want = repeat.repeatString("A", 21),
    },
    .{
        .desc = "flate-notes §3.2 stream 1, length extra bits the other way: 22 bytes of 'A'",
        .source = &hex("73c40a00"),
        .want = repeat.repeatString("A", 22),
    },
    .{
        .desc = "flate-notes §3.2 stream 2: 70 literals 'A' + <length 3, distance 67>",
        .source = &hex("737474747474747474747474747474747474747474747474747474747474" ++
            "747474747474747474747474747474747474747474747474747474747474" ++
            "74747474747474747474041a0100"),
        .want = repeat.repeatString("A", 73),
    },
    .{
        .desc = "RFC 1951 §3.2.3: <length = 5, distance = 2> adds X,Y,X,Y,X",
        .source = &hex("8b88044300"),
        .want = "XYXYXYX",
    },
    .{
        .desc = "RFC 1951 §3.2.4: stored block header at a non-byte offset",
        .source = &hex("4a04040200fdff6263"),
        .want = "abc",
    },
    .{
        .desc = "RFC 1951 §3.2.7: repeat code 16, zero runs 17/18, single 1-bit distance code",
        .source = &hex("0de0b5010000000220dc66e8ff2729a06e"),
        .want = "ABCCCC",
    },
    // Zig std's three raw micro-streams (`std/compress/flate/Decompress.zig`,
    // MIT, in-tree), one per block kind: a stored block, a fixed block, and a
    // dynamic block.
    .{
        .desc = "std.compress.flate micro-stream: stored block, 'Hello world'",
        .source = &hex("010c00f3ff48656c6c6f20776f726c640a"),
        .want = "Hello world\n",
    },
    .{
        .desc = "std.compress.flate micro-stream: fixed block, 'Hello world'",
        .source = &hex("f348cdc9c95728cf2fca49e10200"),
        .want = "Hello world\n",
    },
    .{
        .desc = "std.compress.flate micro-stream: dynamic block, 'ABCDEABCD ABCDEABCD'",
        .source = &hex("3dc6391100000c02302bb5521eff963816965c1e94cb6d01"),
        .want = "ABCDEABCD ABCDEABCD",
    },
};

/// The nine `testdata/huffman-*` `.in`/`.golden` pairs, embedded verbatim.
/// `.golden` is Go's `writeBlockHuff(false, ...)` output: a single block with
/// BFINAL clear, so nothing marks the end of the stream and verbatim it is a
/// truncated stream. The tests below check both readings. Verbatim it must
/// return `error.Truncated` after producing exactly `.in`, and with BFINAL set
/// on that one block it is a complete stream that must decode to `.in`. Both
/// agree with python3's zlib (`wbits=-15`).
/// A raw deflate stream python3's zlib wrote against a preset dictionary
/// (`zlib.compressobj(6, DEFLATED, -15, 9, Z_DEFAULT_STRATEGY, dict)`), the
/// dictionary, and the plaintext. The stream's one match reaches into the
/// dictionary's tail, so it is `InvalidMatch` without the dictionary.
pub const dict_stream = hex("2bc6a2069b18ba3e00");
pub const dict_stream_dict = "she sells seashells by the seashore\n";
pub const dict_stream_plain = "she sells seashells she sells seashells by the seashore\n";

/// The straddling match: python3's stream for `"abcdefgh" ** 3` against the
/// 8-byte dictionary `"abcdefgh"` is one match at distance 8 from position 0.
/// Its first 8 bytes come from the dictionary and its tail continues at the
/// output's start — the dictionary is conceptually in front of the output
/// (`§3.2.3`), so the byte after its last is the output's first.
pub const dict_straddle_stream = hex("4bc4410300");
pub const dict_straddle_dict = "abcdefgh";
pub const dict_straddle_plain = repeat.repeatString("abcdefgh", 3);

pub const huffman_fixtures: [9]HuffmanFixture = .{
    .{
        .name = "huffman-null-max",
        .input = fixtures.huffman_null_max_in,
        .golden = fixtures.huffman_null_max_golden,
    },
    .{
        .name = "huffman-pi",
        .input = @embedFile("testdata/huffman-pi.in"),
        .golden = fixtures.huffman_pi_golden,
    },
    .{
        .name = "huffman-rand-1k",
        .input = fixtures.huffman_rand_1k_in,
        .golden = fixtures.huffman_rand_1k_golden,
    },
    .{
        .name = "huffman-rand-limit",
        .input = @embedFile("testdata/huffman-rand-limit.in"),
        .golden = fixtures.huffman_rand_limit_golden,
    },
    .{
        .name = "huffman-rand-max",
        .input = fixtures.huffman_rand_max_in,
        .golden = fixtures.huffman_rand_max_golden,
    },
    .{
        .name = "huffman-shifts",
        .input = @embedFile("testdata/huffman-shifts.in"),
        .golden = fixtures.huffman_shifts_golden,
    },
    .{
        .name = "huffman-text-shift",
        .input = @embedFile("testdata/huffman-text-shift.in"),
        .golden = fixtures.huffman_text_shift_golden,
    },
    .{
        .name = "huffman-text",
        .input = @embedFile("testdata/huffman-text.in"),
        .golden = fixtures.huffman_text_golden,
    },
    .{
        .name = "huffman-zero",
        .input = @embedFile("testdata/huffman-zero.in"),
        .golden = fixtures.huffman_zero_golden,
    },
};

/// Bit `bit` of `stream`, counting from bit 0 of byte 0: the order deflate
/// packs bits in (`§3.1.1`).
fn bitAt(stream: []const u8, bit: usize) u1 {
    return @intCast((stream[bit / 8] >> @intCast(bit % 8)) & 1);
}

const final_empty_block_bits: u10 = 0b0000000011;

/// `count` bits of `stream` from `bit`, LSB-of-value first.
fn readBits(stream: []const u8, bit: usize, comptime count: u6) u64 {
    var value: u64 = 0;
    for (0..count) |i| value |= @as(u64, bitAt(stream, bit + i)) << @intCast(i);
    return value;
}

/// A test double for the checksum hook. It folds bytes with
/// `value = value * 31 + byte`, which is order-sensitive but no real checksum:
/// a dropped, doubled, or reordered byte changes `value`, so it witnesses that
/// the hook saw every byte exactly once, in stream order. `hook` wraps it in
/// the `Checksum` interface; the containers bring the real CRC-32 and Adler-32
/// kernels.
pub const TestChecksum = struct {
    value: u64,

    /// A checksum before any byte: zero.
    pub const init: TestChecksum = .{ .value = 0 };

    /// The hook's update entry (`Checksum.update_fn`).
    pub fn update(context: *anyopaque, bytes: []const u8) void {
        const self: *TestChecksum = @ptrCast(@alignCast(context));
        for (bytes) |byte| self.value = self.value *% 31 +% byte;
    }

    /// Fold `bytes` directly: the digest a hook over them must hold.
    pub fn fold(bytes: []const u8) u64 {
        var value: u64 = 0;
        for (bytes) |byte| value = value *% 31 +% byte;
        return value;
    }

    /// The hook over this state.
    pub fn hook(self: *TestChecksum) Checksum {
        return .{ .context = self, .update_fn = update };
    }
};

/// Check that `stream` ends with the final empty fixed block: BFINAL=1,
/// BTYPE=01, and the seven-bit end-of-block code (`§3.2.3`, `§3.2.6`), ten
/// bits in all, followed by at most seven zero padding bits. The ending is
/// found from the stream's last set bit, so the check holds at any bit offset,
/// not only when the ending is byte aligned.
pub fn expectFinalEmptyBlock(stream: []const u8) !void {
    const total_bits = stream.len * 8;
    var last_set: ?usize = null;
    var bit = total_bits;
    while (bit > 0) {
        bit -= 1;
        if (bitAt(stream, bit) != 0) {
            last_set = bit;
            break;
        }
    }
    const p = last_set orelse return error.TestUnexpectedResult;
    try testing.expect(p >= 1);
    try testing.expectEqual(final_empty_block_bits, readBits(stream, p - 1, 10));
    // At most seven zero bits of padding follow the ten ending bits.
    try testing.expect(total_bits - (p - 1) <= 10 + 7);
}

test "golden decode: golang/go TestStreams" {
    // The primary conformance table: every degenerate dynamic-header corner,
    // the alphabet-cap rows (HLIT/HDIST limits, reserved symbols), a raw
    // stored block, and the issue-10426/11030/11033 regressions. Spec:
    // rfc1951-deflate.txt §3.2.3, §3.2.6, §3.2.7.
    var target: [512]u8 = undefined;
    for (stream_cases) |tc| try checkStreamCase(&target, tc);
}

test "golden decode: golang/go TestStreams, exact-cap decodes" {
    // The same table decoded into a target of exactly the expected size: any
    // write past the decoded length is an out-of-bounds write.
    var target: [512]u8 = undefined;
    for (stream_cases) |tc| {
        switch (tc.expect) {
            .ok => |want| {
                if (want.len > target.len) continue;
                const n = try decompress(tc.source, target[0..want.len], null);
                try testing.expectEqualSlices(u8, want, target[0..n]);
            },
            else => {},
        }
    }
}

test "golden decode: golang/go TestTruncatedStreams, every prefix" {
    // Spec: rfc1951-deflate.txt §3.2.3 — the stream ends at the first block
    // with BFINAL=1, so a prefix that stops earlier must return
    // `error.Truncated`.
    const data = truncated_streams_data;
    var target: [64]u8 = undefined;
    for (0..data.len) |prefix_len| {
        sentinel.fill(&target);
        const result = decompress(data[0..prefix_len], &target, null);
        if (result) |n| {
            print("\nFAIL: prefix {d} decoded {d} bytes, want Truncated\n", .{ prefix_len, n });
            return error.TestUnexpectedResult;
        } else |err| {
            if (err != error.Truncated) {
                print("\nFAIL: prefix {d}: {s}, want Truncated\n", .{
                    prefix_len, @errorName(err),
                });
                return err;
            }
        }
    }
}

test "golden decode: golang/go TestReaderTruncated" {
    // Spec: rfc1951-deflate.txt §3.2.3/§3.2.4 — truncated stored headers,
    // partial fixed-block payloads, mid-match truncation. Every one must
    // return `error.Truncated` with the partial output Go expects, and must
    // leave the sentinels past that partial output untouched.
    var target: [64]u8 = undefined;
    for (truncated_cases) |tc| {
        sentinel.fill(&target);
        const result = decompress(tc.source, &target, null);
        if (result) |n| {
            print("\nFAIL: decoded {d} bytes, want Truncated\n", .{n});
            return error.TestUnexpectedResult;
        } else |err| {
            try testing.expectEqual(error.Truncated, err);
        }
        try testing.expectEqualSlices(u8, tc.partial, target[0..tc.partial.len]);
        try sentinel.expect(&target, tc.partial.len);
    }
}

test "golden decode: golang/go deflateTests rows" {
    // Every Go `out` is a valid stream that must decode to `in`. Spec:
    // rfc1951-deflate.txt §3.2.3 (empty stream `03 00`), §3.2.4 (stored
    // blocks with LEN/NLEN), §3.2.6 (fixed blocks).
    var target: [64]u8 = undefined;
    for (deflate_cases) |tc| try checkDecode(&target, tc.source, tc.want);
}

test "golden decode: Huffman lookahead past the final block" {
    // RFC 1951 §3.2.3, §3.2.5: trailing bytes keep even the last match in
    // the fast loop. The length-3, distance-67 match must write only 3 bytes.
    var target: [512]u8 = undefined;
    var padded: [128]u8 = @splat(0xff);
    for (micro_cases) |tc| {
        fastmem.copy(u8, padded[0..tc.source.len], tc.source);
        try checkDecode(&target, &padded, tc.want);
    }

    // The first match starts in the dictionary and continues in the output.
    const stream = dict_straddle_stream ++ @as([16]u8, @splat(0xff));
    try checkDecodeDict(&target, &stream, dict_straddle_dict, dict_straddle_plain);
    try testing.expectError(error.InvalidMatch, decompress(&stream, &target, "abc"));
}

test "golden decode: Huffman tail resumes mid-byte and checks the distance before the cap" {
    // RFC 1951 §3.2.3, §3.2.5-§3.2.6: 'A', <257,1>, 16 literals, <258,1>.
    // At the exact cap the first match leaves 274 bytes free. The slow path
    // resumes at bit 29. The last distance starts at bit 165.
    const stream = hex("731cf12031293925352d3d23332b3b27372fbf60140000");
    const want = repeat.repeatString("A", 258) ++ "abcdefghijklmnop" ++
        repeat.repeatString("p", 258);
    var target: [want.len + sentinel.len]u8 = undefined;
    try checkDecode(&target, &stream, want);

    sentinel.fill(&target);
    const short = target[0 .. want.len - 1];
    try testing.expectError(error.BufferTooSmall, decompress(&stream, short, null));
    try sentinel.expect(&target, 274);
    try testing.expectError(error.Truncated, decompress(stream[0..21], short, null));
    // Distance 275 with only 274 bytes of history, and no room for the match.
    const bad = hex("731cf12031293925352d3d23332b3b27372fbf60344800");
    try testing.expectError(error.InvalidMatch, decompress(&bad, short, null));
    try sentinel.expect(&target, 274);
}

test "golden decode: RFC 1951 and flate-notes micro-streams" {
    // Spec: rfc1951-deflate.txt §3.1.1 (packing), §3.2.3 (overlap copy),
    // §3.2.4 (stored alignment), §3.2.7 (repeat codes); flate-notes.md §3.2.
    var target: [128]u8 = undefined;
    for (micro_cases) |tc| {
        checkDecode(&target, tc.source, tc.want) catch |err| {
            print("\nFAIL: {s}\n", .{tc.desc});
            return err;
        };
    }
}

test "golden decode: golang/go testdata huffman-* pairs" {
    // Spec: rfc1951-deflate.txt §3.2.6/§3.2.7 — real dynamic and stored
    // blocks over 242 KB of reference data. `.golden` verbatim is a non-final
    // block (BFINAL clear), so it must return `error.Truncated` after
    // producing exactly `.in`; with BFINAL set on that single block it is a
    // complete stream and must decode to `.in`.
    const allocator = testing.allocator;
    const target = try allocator.alloc(u8, 65536);
    defer allocator.free(target);
    const stream = try allocator.alloc(u8, 65540);
    defer allocator.free(stream);

    for (huffman_fixtures) |fixture| {
        try testing.expect(fixture.golden.len <= stream.len);

        // Verbatim: truncated, with the full input already decoded.
        sentinel.fill(target);
        const result = decompress(fixture.golden, target, null);
        if (result) |n| {
            print("\nFAIL ({s}): decoded {d} bytes, want Truncated\n", .{ fixture.name, n });
            return error.TestUnexpectedResult;
        } else |err| {
            try testing.expectEqual(error.Truncated, err);
        }
        try testing.expectEqualSlices(u8, fixture.input, target[0..fixture.input.len]);
        try sentinel.expect(target, fixture.input.len);

        // With BFINAL set on the fixture's single block: a complete stream.
        fastmem.copy(u8, stream[0..fixture.golden.len], fixture.golden);
        const complete = stream[0..fixture.golden.len];
        complete[0] |= 1;
        checkDecode(target, complete, fixture.input) catch |err| {
            print("\nFAIL: {s}\n", .{fixture.name});
            return err;
        };
    }
}

test "golden decode: empty stream and empty non-final block" {
    // Spec: rfc1951-deflate.txt §3.2.3 — a single final empty block is a valid
    // stream; §3.2.4 — LEN 0 is legal, so an empty non-final block is too.
    var target: [4]u8 = undefined;
    try checkDecode(&target, &hex("0300"), ""); // final empty fixed block
    // A final empty stored block, with the bytes after it ignored.
    try checkDecode(&target, &hex("010000ffff0300"), "");
    try checkDecode(&target, &hex("000000ffff010000ffff"), ""); // empty stored, non-final
}

test "golden decode: the dictionary fixtures (python3's zlib with a zdict)" {
    // python3's zlib (the C reference) wrote both streams against a preset
    // dictionary. Without the dictionary the reach is past the history
    // (`InvalidMatch`, `§3.2.3`); with it the stream decodes, including the
    // straddling match whose tail continues at the output's start.
    const gpa = testing.allocator;
    const target = try gpa.alloc(u8, dict_straddle_plain.len + sentinel.len);
    defer gpa.free(target);

    try checkDecodeDict(target, &dict_stream, dict_stream_dict, dict_stream_plain);
    try checkDecodeDict(
        target,
        &dict_straddle_stream,
        dict_straddle_dict,
        dict_straddle_plain,
    );

    for ([_][]const u8{ &dict_stream, &dict_straddle_stream }) |stream| {
        // A failed decode may leave a partial prefix in the target; only the
        // error is contractual.
        try testing.expectError(error.InvalidMatch, decompress(stream, target, null));
        // A dictionary too short for the stream's reach is the same error: the
        // distance is past the supplied history.
        try testing.expectError(error.InvalidMatch, decompress(stream, target, "abc"));
    }
}

test "golden decode: BufferTooSmall leaves the cap untouched" {
    // `target` is a cap: a stream that does not fit is `error.BufferTooSmall`,
    // reported before the overflowing write, and the bytes at and past the cap
    // are untouched.
    const source = &hex("000800f7ff11111111111111110300"); // 8 bytes of 0x11
    var target: [4]u8 = undefined;
    sentinel.fill(&target);
    try testing.expectError(error.BufferTooSmall, decompress(source, &target, null));
    try sentinel.expect(&target, 0);
}

/// Test-input shapes: repetitive text, PRNG bytes (incompressible, so the
/// stored fallback runs), markup, a single-byte run, and a mix of structured
/// and random bytes. The round-trip tests in encode.zig and Writer.zig share
/// `makeShape`. The benchmark builds the same set with its own copy, because a
/// bench binary cannot import test code.
pub const Shape = enum { text, random, html, rle, mixed };

/// Allocate `len` bytes of `shape` with `allocator`; the caller frees them. The
/// content is deterministic: `.random` and `.mixed` use fixed PRNG seeds.
pub fn makeShape(allocator: Allocator, shape: Shape, len: usize) ![]u8 {
    const buf = try allocator.alloc(u8, len);
    switch (shape) {
        .text => {
            const phrase = "the quick brown fox jumps over the lazy dog. ";
            var i: usize = 0;
            while (i < len) {
                const n = @min(phrase.len, len - i);
                fastmem.copy(u8, buf[i..][0..n], phrase[0..n]);
                i += n;
            }
        },
        .random => {
            var rng: std.Random.DefaultPrng = .init(0xC0FFEE);
            for (buf) |*b| b.* = rng.random().int(u8);
        },
        .html => {
            const phrase = "<div class=\"row\"><span>hello</span><span>flate</span></div>";
            var i: usize = 0;
            while (i < len) {
                const n = @min(phrase.len, len - i);
                fastmem.copy(u8, buf[i..][0..n], phrase[0..n]);
                i += n;
            }
        },
        .rle => fastmem.set(u8, buf, 0x41),
        .mixed => {
            var rng: std.Random.DefaultPrng = .init(0x5A4BEEF);
            for (buf, 0..) |*b, i| b.* = @truncate(rng.random().int(u8) ^ @as(u8, @truncate(i)));
        },
    }
    return buf;
}
