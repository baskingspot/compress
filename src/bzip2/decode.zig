//! The one-shot bzip2 decoder: `decompress`, `decompressBuffered`, and
//! `decompressCounted` decode one stream from a byte slice into a
//! caller-owned buffer, with no heap allocation.
//!
//! `target` is a cap, not a promise: the format records no decoded length,
//! and a block can expand by at most 259/5 of its symbol capacity
//! (`max_block_expansion` at level 9), while a stream may hold any number of
//! blocks. Nothing is written past `target`, and `BufferTooSmall` is
//! returned before the write that would. The stream ends on the byte holding
//! the footer's last CRC bit; bytes after it are ignored (`decompress`) or
//! reported (`decompressCounted.source_len`).
//!
//! bzip2 has no published specification; the contract is libbzip2 1.0.8's
//! source (`docs/specs/README.md` records the absence). API: README.md.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const fastmem = @import("fastmem");
const fixtures = @import("fixtures");

const internal = @import("../internal/root.zig");
const sentinel = internal.sentinel;
const repeat = @import("../repeat.zig");
const bits = @import("bits.zig");
const block = @import("block.zig");
const buffer_mod = @import("buffer.zig");
const bwt_layer = @import("bwt.zig");
const common = @import("common.zig");
const crc32 = @import("crc32.zig");
const frame = @import("frame.zig");
const golden = @import("golden.zig");
const huffman = @import("huffman.zig");

/// The decoder's caller-owned workspace: 3,637,440 bytes. See
/// `buffer.zig` for the pinned layout; the streaming `Reader.Buffer` is the
/// same type.
pub const Buffer = buffer_mod.Buffer;
/// The worst-case decoded bytes one block can produce at level 9: every 5
/// symbols (4 equal bytes plus count 255) expand to 259 bytes
/// (`C:bzlib.c:536-682`; T §2.2.1.1).
pub const max_block_expansion: usize = common.max_block_expansion;
/// The largest BWT block, at level 9: `100000 * 9` symbols
/// (`C:decompress.c:358`).
pub const max_block_size: usize = common.max_block_size;

/// Everything the one-shot decode reports: the framing, tree, block, and
/// checksum layers' refusals, plus `BufferTooSmall`. The streaming `Reader`
/// reports the same names in its `err` field, minus `BufferTooSmall`.
pub const DecompressError = error{
    /// `target` cannot hold the decoded stream.
    BufferTooSmall,
    /// The input ended before the stream did (`C:bzip2.c:529-530,620-623`).
    Truncated,
    /// `BZh[1-9]` was violated (`C:decompress.c:197-209`; T §2.2.2).
    BadHeader,
    /// A 48-bit block or end marker is not one of the two valid patterns
    /// (`C:decompress.c:222-235,588-599`; T7).
    BadBlockMagic,
    /// The symbol map is empty (`C:decompress.c:283-284`; T §2.2.3.2.1).
    BadSymbolMap,
    /// nGroups is outside 2..6 (`C:decompress.c:287-288`).
    BadTreeCount,
    /// nSelectors is zero (`C:decompress.c:289-290`).
    BadSelectorCount,
    /// A selector value reaches nGroups, or the selector list runs out
    /// (`C:decompress.c:291-306,76-79`; T §2.2.3.2.2).
    BadSelector,
    /// A code length leaves 1..20 (`C:decompress.c:322-335`).
    BadCodeLength,
    /// A Huffman bit pattern runs past the 20-bit cap or lands outside the
    /// declared alphabet (`C:decompress.c:90-100`; T §2.2.3.2.3).
    BadHuffmanCode,
    /// The RLE2 run accumulator reaches 2 MiB (`C:decompress.c:390-396`).
    BadRunLength,
    /// The block symbol count reaches `100000 * level`
    /// (`C:decompress.c:408-427`).
    BlockOverflow,
    /// origPtr is outside the block, or past the early
    /// `10 + 100000*level` bound (`C:decompress.c:263-264,497-498`).
    BadOrigPtr,
    /// The inverse-BWT tables or walk pointer are out of bounds
    /// (`C:decompress.c:501-522,565-580`; T11).
    BadBwt,
    /// RLE1 ends on four equal bytes with no count byte
    /// (`C:bzlib.c:536-682,706-804`; T §2.2.1.1).
    BadRle,
    /// A block's CRC-32/BZIP2 does not match its header's BlockCRC
    /// (`C:bzlib.c:824-831`).
    WrongBlockChecksum,
    /// The footer's combined CRC does not match the folded block CRCs
    /// (`C:decompress.c:601-612`, `C:bzlib.c:832-849`).
    WrongStreamChecksum,
};

comptime {
    // The README's vocabulary, name for name: a layer gaining a name fails
    // the build here, and the closed set callers match on cannot drift.
    @setEvalBranchQuota(100_000);
    const vocabulary = [_][]const u8{
        "BufferTooSmall",
        "Truncated",
        "BadHeader",
        "BadBlockMagic",
        "BadSymbolMap",
        "BadTreeCount",
        "BadSelectorCount",
        "BadSelector",
        "BadCodeLength",
        "BadHuffmanCode",
        "BadRunLength",
        "BlockOverflow",
        "BadOrigPtr",
        "BadBwt",
        "BadRle",
        "WrongBlockChecksum",
        "WrongStreamChecksum",
    };
    const set = @typeInfo(DecompressError).error_set.error_names.?;
    assert(set.len == vocabulary.len);
    for (vocabulary) |name| {
        var found = false;
        for (set) |entry| {
            if (std.mem.eql(u8, name, entry)) found = true;
        }
        assert(found);
    }
}

/// What `decompressCounted` decoded: the bytes written to `target`, and the
/// bytes of `source` the stream took, through its last byte.
pub const Decompressed = struct {
    target_len: usize,
    source_len: usize,
};

/// Decode one bzip2 stream from `source` into `target` and return the
/// decoded length.
///
/// The format records no decoded length, so `target` is a cap: a stream
/// that would write past it fails `error.BufferTooSmall` before that write.
/// Bytes after the stream's last byte are ignored; `decompressCounted`
/// reports where the stream ended.
///
/// Zero bytes of input is `Truncated` (no stream began; the empty stream is
/// the 14-byte `BZh<level>` + end marker + zero combined CRC and decodes to
/// zero bytes). On any error `target` can hold partial output, which must
/// not be used. The convenience form: its `Buffer`, 3,637,440 bytes, rides
/// this frame, so give decoding threads 4 MiB or more of stack.
/// `decompressBuffered` is the same decode over a caller-placed `Buffer`.
/// Nothing is allocated.
pub fn decompress(source: []const u8, target: []u8) DecompressError!usize {
    var workspace: Buffer = undefined;
    return decompressBuffered(source, target, &workspace);
}

/// `decompress` over a caller-placed `Buffer` instead of the stack, so the
/// thread needs only the layers' KiB-scale scratch. The result is the same.
pub fn decompressBuffered(
    source: []const u8,
    target: []u8,
    buffer: *Buffer,
) DecompressError!usize {
    return (try decompressCounted(source, target, buffer)).target_len;
}

/// `decompressBuffered`, also reporting the stream's length in `source`, so
/// a caller can find the bytes after the stream or refuse them. Same errors
/// and costs.
pub fn decompressCounted(
    source: []const u8,
    target: []u8,
    buffer: *Buffer,
) DecompressError!Decompressed {
    const state = buffer;
    var br: bits.BitReader = .init(source);
    const header = try frame.readStreamHeader(bits.BitReader, &br);
    state.state.combined_crc = 0;
    var pos: usize = 0;
    while (true) {
        const magic = try frame.readMagic(bits.BitReader, &br);
        switch (magic) {
            .block => {
                try block.read(bits.BitReader, &br, state, header.level);
                const out = try block.emit(state, target[pos..]);
                pos += out.written;
                // The block had more output than the cap holds: `target` is
                // full and no byte past it was written.
                if (!out.done) return error.BufferTooSmall;
            },
            .end => {
                const stored = try frame.readCombinedCrc(bits.BitReader, &br);
                if (stored != state.state.combined_crc) return error.WrongStreamChecksum;
                // T §2.2.4 — the 0..7 padding bits stay in the last CRC
                // byte; the stream ends at that byte boundary regardless of
                // their value (T6).
                const source_len: usize = @intCast(br.bytesConsumed());
                assert(br.bytesConsumed() == br.loadedBytes());
                assert(source_len <= source.len);
                return .{ .target_len = pos, .source_len = source_len };
            },
        }
    }
}

/// The layers the one-shot surface composes, reachable under `decode` for
/// the golden and fuzz tests; callers use `decompress*` above.
pub const layers = struct {
    pub const bits_reader = bits;
    pub const block_layer = block;
    pub const buffer_type = buffer_mod;
    pub const bwt = bwt_layer;
    pub const common_consts = common;
    pub const crc32_kernel = crc32;
    pub const frame_layer = frame;
    pub const huffman_layer = huffman;
};

// ---------------------------------------------------------------------------
// Tests. Spec: C:decompress.c (the framing, block, and checksum contract),
// C:bzlib.c:536-849, T §2.2. The fixtures are `golden.zig`'s, each verified
// against libbz2 1.0.8 (python3's bz2 and the CLI). Every successful decode
// runs the sentinel overrun rule.
// ---------------------------------------------------------------------------

/// The buffered forms' state for the tests: static, as a caller keeps it.
var test_buffer: Buffer = undefined;

/// Decode `source` into a sentinel-filled target with `guard_len` bytes of
/// slack, check the output and the untouched tail.
fn expectDecode(source: []const u8, expected: []const u8) !void {
    const guard_len = 64;
    const target = try testing.allocator.alloc(u8, expected.len + guard_len);
    defer testing.allocator.free(target);
    sentinel.fill(target);
    const n = try decompress(source, target);
    try testing.expectEqual(expected.len, n);
    try testing.expectEqualSlices(u8, expected, target[0..n]);
    try sentinel.expect(target, n);
}

/// Decode `source` into a fixed sentinel-filled target and expect `want`;
/// the guard past the cap must stay untouched even on an error.
fn expectDecodeError(source: []const u8, want: DecompressError) !void {
    const cap = 4096;
    var backing: [cap + 64]u8 = undefined;
    sentinel.fill(&backing);
    try testing.expectError(want, decompress(source, backing[0..cap]));
    try sentinel.expect(&backing, cap);
}

/// Decode through the buffered form too and expect equality with the stack
/// form; the sentinel check runs on both.
fn expectBothDecode(source: []const u8, expected: []const u8) !void {
    try expectDecode(source, expected);
    const guard_len = 64;
    const target = try testing.allocator.alloc(u8, expected.len + guard_len);
    defer testing.allocator.free(target);
    sentinel.fill(target);
    const n = try decompressBuffered(source, target, &test_buffer);
    try testing.expectEqual(expected.len, n);
    try testing.expectEqualSlices(u8, expected, target[0..n]);
    try sentinel.expect(target, n);
}

test "decode: the layer types are reachable and the README figures pinned" {
    // The README's constants and the pinned Buffer size.
    try testing.expectEqual(@as(usize, 900_000), max_block_size);
    try testing.expectEqual(@as(usize, 46_620_000), max_block_expansion);
    try testing.expectEqual(@as(usize, 3_637_440), @sizeOf(Buffer));
    testing.refAllDecls(layers);
}

test "decode: the error vocabulary is the README's list" {
    // 17 names, the README's list; the comptime block above checks each one.
    try testing.expectEqual(@as(usize, 17), @typeInfo(DecompressError).error_set.error_names.?.len);
}

test "decode: the empty stream family decodes to zero bytes at every level" {
    // T5 — the 14-byte empty stream is `BZh<level>` + end magic + combined
    // CRC 0; zero-byte input is not a stream.
    var target: [64]u8 = undefined;
    sentinel.fill(&target);
    try testing.expectError(error.Truncated, decompress(&[_]u8{}, &target));
    try sentinel.expect(&target, 0);

    for (golden.empty_streams) |stream| {
        try testing.expectEqual(@as(usize, 14), stream.len);
        sentinel.fill(&target);
        const n = try decompress(&stream, &target);
        try testing.expectEqual(@as(usize, 0), n);
        try sentinel.expect(&target, n);
        const counted = try decompressCounted(&stream, &target, &test_buffer);
        try testing.expectEqual(@as(usize, 0), counted.target_len);
        try testing.expectEqual(@as(usize, 14), counted.source_len);
    }
}

test "decode: the hand-composed minimal streams" {
    // The single-symbol blocks (dsnet MinSymMap and JunkPadding), the
    // HelloWorld stream, and the two-block stream (the research notes'
    // 0x1ed863b5 / 0xb9882fd1 / 0x8438e8bb example).
    try expectBothDecode(&golden.min_sym_map, &[_]u8{0x00});
    try expectBothDecode(&golden.junk_padding, &[_]u8{0x00});
    try expectBothDecode(&golden.hello_world, "Hello, world!");
    try expectBothDecode(&golden.hello_world_two_blocks, "Hello, world!Hello, world!");

    const multi = repeat.repeatString("abcdefghij", 12_000);
    try expectDecode(&golden.two_block_level1, multi);
}

test "decode: a stream ends on its last byte; trailing bytes are the caller's" {
    // T4 — decompress ignores whatever follows the stream; counted reports
    // the boundary. The dsnet concatenated stream is two copies of
    // "Hello, world!"; one call decodes the first only.
    // A heap copy keeps the source pointer out of comptime: fastmem's
    // aarch64 small path loads a vector through it, which needs a runtime
    // pointer.
    const stream = try testing.allocator.dupe(u8, &golden.hello_world);
    defer testing.allocator.free(stream);
    var framed: [256]u8 = undefined;
    fastmem.copy(u8, framed[0..stream.len], stream);
    fastmem.set(u8, framed[stream.len..][0..8], 0xa5);
    var target: [64]u8 = undefined;
    sentinel.fill(&target);
    const n = try decompress(framed[0 .. stream.len + 8], &target);
    try testing.expectEqualStrings("Hello, world!", target[0..n]);
    try sentinel.expect(&target, n);

    const counted = try decompressCounted(framed[0 .. stream.len + 8], &target, &test_buffer);
    try testing.expectEqual(@as(usize, 13), counted.target_len);
    try testing.expectEqual(@as(usize, stream.len), counted.source_len);

    // A second full stream follows: still one stream per call, source_len
    // stops at the first's last byte.
    const both = golden.hello_world_two_streams[0 .. stream.len * 2];
    sentinel.fill(&target);
    const counted_both = try decompressCounted(both, &target, &test_buffer);
    try testing.expectEqual(@as(usize, 13), counted_both.target_len);
    try testing.expectEqual(@as(usize, stream.len), counted_both.source_len);
    try testing.expectEqualStrings("Hello, world!", target[0..13]);
    try sentinel.expect(&target, 13);
}

test "decode: the target is a cap; BufferTooSmall before any write past it" {
    // The README's contract — every block first, then the exact cap.
    var tiny: [1]u8 = undefined;
    sentinel.fill(&tiny);
    try testing.expectError(error.BufferTooSmall, decompress(&golden.hello_world, &tiny));
    // Nothing past the cap exists to write; the one byte holds partial output.
    const multi = repeat.repeatString("abcdefghij", 12_000);
    var block_target: [4096]u8 = undefined;
    sentinel.fill(&block_target);
    try testing.expectError(
        error.BufferTooSmall,
        decompress(&golden.two_block_level1, &block_target),
    );

    // Exact target length succeeds and leaves the guard untouched.
    const exact = try testing.allocator.alloc(u8, multi.len + 16);
    defer testing.allocator.free(exact);
    sentinel.fill(exact);
    const n = try decompress(&golden.two_block_level1, exact);
    try testing.expectEqual(multi.len, n);
    try testing.expectEqualSlices(u8, multi, exact[0..n]);
    try sentinel.expect(exact, n);

    // One byte short fails.
    {
        const short = try testing.allocator.alloc(u8, multi.len - 1);
        defer testing.allocator.free(short);
        sentinel.fill(short);
        try testing.expectError(
            error.BufferTooSmall,
            decompress(&golden.two_block_level1, short),
        );
    }
}

test "decode: an exact cap completes a block ending in a zero count byte" {
    // RLE1-2 decodes four bytes from `AAAA` + count 0: the count byte emits
    // nothing, so a 4-byte target is exact and a 3-byte one is
    // BufferTooSmall (the block is not finished at byte three).
    var target: [4]u8 = undefined;
    sentinel.fill(&target);
    const n = try decompress(&golden.rle1_2, &target);
    try testing.expectEqual(@as(usize, 4), n);
    try testing.expectEqualStrings("AAAA", &target);
    var short: [3]u8 = undefined;
    sentinel.fill(&short);
    try testing.expectError(error.BufferTooSmall, decompress(&golden.rle1_2, &short));
}

test "decode: the golden corpus through the public entry point" {
    // One vector per hand-built and dsnet shape, byte-exact, sentinel
    // checked, through both decompress and decompressBuffered.
    const cases = [_]golden.Case{
        .{
            .name = "prefix_trees_1",
            .bytes = &golden.prefix_trees_1,
            .plain = "03791589269",
        },
        .{
            .name = "prefix_trees_2",
            .bytes = &golden.prefix_trees_2,
            .plain = "071876222607",
        },
        .{
            .name = "non_reversible_bwt",
            .bytes = &golden.non_reversible_bwt,
            .plain = golden.a404,
        },
        .{
            .name = "rle1_1",
            .bytes = &golden.rle1_1,
            .plain = repeat.repeatString("A", 259),
        },
        .{ .name = "rle1_2", .bytes = &golden.rle1_2, .plain = "AAAA" },
        .{ .name = "rle1_4", .bytes = &golden.rle1_4, .plain = "AAAAAAAA" },
        .{ .name = "rle1_5", .bytes = &golden.rle1_5, .plain = "AAAAAAAA" },
        .{
            .name = "max_tree_sels",
            .bytes = fixtures.max_tree_sels_bz2,
            .plain = "Hello, world!",
        },
    };
    for (cases) |case| try expectBothDecode(case.bytes, case.plain);
}

test "decode: the Go and libbzip2 fixtures decode byte-exact" {
    // Go compress/bzip2's testdata and TestReader inline vectors.
    try expectBothDecode(&golden.go_hello_world, "hello world\n");
    try expectBothDecode(&golden.go_zeros_32, repeat.repeatString("\x00", 32));
    try expectBothDecode(&golden.go_random_rle1, &golden.go_random_rle1_plain);
    try expectBothDecode(fixtures.pass_random1_bz2, fixtures.pass_random1_bin);
    try expectBothDecode(fixtures.pass_random2_bz2, fixtures.pass_random2_bin);

    // 1 MiB zeros and 1 MiB sawtooth: allocate the expected output.
    const zeros = try testing.allocator.alloc(u8, 1 << 20);
    defer testing.allocator.free(zeros);
    fastmem.set(u8, zeros, 0);
    try expectDecode(&golden.go_zeros_1m, zeros);
    const saw = try testing.allocator.alloc(u8, 1 << 20);
    defer testing.allocator.free(saw);
    for (saw, 0..) |*byte, i| byte.* = @truncate(i);
    try expectDecode(fixtures.pass_sawtooth_bz2, saw);

    // libbzip2's sample1..3 (levels 1, 2, 3): sample3 is byte-pinned to
    // its reference output; sample1/2 decode through their stored CRCs with
    // the reference's decoded lengths.
    try expectBothDecode(fixtures.sample3_bz2, fixtures.sample3_ref);
    const sample1 = try testing.allocator.alloc(u8, 98_696 + 64);
    defer testing.allocator.free(sample1);
    sentinel.fill(sample1);
    const n1 = try decompress(fixtures.sample1_bz2, sample1);
    try testing.expectEqual(@as(usize, 98_696), n1);
    try sentinel.expect(sample1, n1);
    const sample2 = try testing.allocator.alloc(u8, 212_340 + 64);
    defer testing.allocator.free(sample2);
    sentinel.fill(sample2);
    const n2 = try decompress(fixtures.sample2_bz2, sample2);
    try testing.expectEqual(@as(usize, 212_340), n2);
    try sentinel.expect(sample2, n2);
}

test "decode: decompressCounted reports the exact boundary for every accepted shape" {
    // T §2.2.4 — the stream ends on the byte holding the footer's last CRC
    // bit, with any padding bits inside that byte; source_len is that byte
    // count, never the next stream or a trailing byte.
    const target = try testing.allocator.alloc(u8, 2_020_000);
    defer testing.allocator.free(target);
    const streams = [_][]const u8{
        &golden.min_sym_map,
        &golden.junk_padding,
        &golden.hello_world,
        &golden.hello_world_two_blocks,
        &golden.go_hello_world,
        &golden.go_zeros_32,
        &golden.go_random_rle1,
        &golden.go_zeros_1m,
        &golden.prefix_trees_1,
        &golden.prefix_trees_2,
        &golden.non_reversible_bwt,
        &golden.rle1_1,
        &golden.rle1_2,
        &golden.rle2_1,
        &golden.randomized_stream,
        &golden.two_block_level1,
    };
    for (streams) |stream| {
        const counted = try decompressCounted(stream, target, &test_buffer);
        try testing.expectEqual(stream.len, counted.source_len);
        try testing.expect(counted.target_len <= target.len);
    }
    // Trailing bytes do not move the reported boundary.
    const tail = [_]u8{ 0xa5, 0xa5, 0xa5, 0xa5, 0xa5, 0xa5, 0xa5, 0xa5 };
    const framed = golden.go_hello_world ++ tail;
    const counted = try decompressCounted(
        &framed,
        target,
        &test_buffer,
    );
    try testing.expectEqual(@as(usize, 12), counted.target_len);
    try testing.expectEqual(golden.go_hello_world.len, counted.source_len);
}

test "decode: the corruption matrix names each class" {
    // Header, magic, counts, selectors, lengths, and checksums: one crafted
    // or dsnet vector per class (T7, T10, T8; C:decompress.c, C:bzlib.c).
    try expectDecodeError(&golden.bad_header_level, error.BadHeader);
    try expectDecodeError(&golden.bad_header_magic, error.BadHeader);
    try expectDecodeError(&golden.bad_block_magic, error.BadBlockMagic);
    try expectDecodeError(&golden.bad_end_magic, error.BadBlockMagic);
    try expectDecodeError(&golden.bad_block_crc, error.WrongBlockChecksum);
    try expectDecodeError(&golden.bad_stream_crc, error.WrongStreamChecksum);
    try expectDecodeError(&golden.bad_sym_map, error.BadSymbolMap);
    try expectDecodeError(&golden.min_trees, error.BadTreeCount);
    try expectDecodeError(&golden.max_trees, error.BadTreeCount);
    try expectDecodeError(&golden.min_tree_sels, error.BadSelectorCount);
    try expectDecodeError(&golden.invalid_tree_sels_1, error.BadSelector);
    try expectDecodeError(&golden.invalid_tree_sels_2, error.BadSelector);
    try expectDecodeError(&golden.empty_block, error.BadOrigPtr);
    try expectDecodeError(&golden.prefix_bits_2, error.BadCodeLength);
    try expectDecodeError(&golden.prefix_bits_4, error.BadCodeLength);
    try expectDecodeError(&golden.prefix_bits_5, error.BadCodeLength);
    try expectDecodeError(&golden.prefix_bits_7, error.BadCodeLength);
    try expectDecodeError(&golden.prefix_trees_3, error.BadHuffmanCode);
    try expectDecodeError(&golden.rle1_3, error.BadRle);
    try expectDecodeError(&golden.rle2_2, error.BlockOverflow);
    try expectDecodeError(&golden.rle2_6, error.BadRunLength);
    // Go issue 8363 ends inside the symbol stream before the 50-symbol
    // selector group runs out; the strict reader reports Truncated, as the
    // reference's EOF does, while Go's zero-padding reaches the selector
    // check.
    try expectDecodeError(&golden.go_issue_8363, error.Truncated);
    try expectDecodeError(&golden.go_bad_huffman_delta, error.BadCodeLength);
    try expectDecodeError(fixtures.fail_issue5747_bz2, error.BlockOverflow);
    // Go issue 13941 (bad block size): the level-1 block symbol count
    // reaches the 100,000-symbol cap.
    try expectDecodeError(&golden.go_issue_13941, error.BlockOverflow);
}

test "decode: a stream cut short anywhere is Truncated, never a short decode" {
    // D24 — every strict prefix of a valid stream fails; none is accepted
    // as a shorter stream.
    const streams = [_][]const u8{
        &golden.hello_world,
        &golden.two_block_level1,
        &golden.min_sym_map,
        &golden.rle1_1,
    };
    // Wide enough for the two-block vector's 120,000 decoded bytes, so a
    // prefix that finishes a block reaches the truncation instead of the cap.
    var target: [128 * 1024]u8 = undefined;
    for (streams) |stream| {
        for (0..stream.len) |n| {
            sentinel.fill(&target);
            try testing.expectError(error.Truncated, decompress(stream[0..n], &target));
        }
    }
    // The 14-byte empty stream's prefixes are all Truncated too.
    for (0..14) |n| {
        const prefix = golden.empty_streams[8][0..n];
        try testing.expectError(error.Truncated, decompress(prefix, &target));
    }
    // A malformed first byte is BadHeader even when it is the whole input.
    try testing.expectError(error.BadHeader, decompress("X", &target));
}

test "decode: amplification is refused by the target cap" {
    // T §2.2.1.1 — a level-9 block of 900,000 `0xff` symbols expands to
    // 46,620,000 bytes (259 per 5); a small cap fails BufferTooSmall after
    // filling only the cap, and the pinned constant is the exact worst case.
    try testing.expectEqual(@as(usize, 46_620_000), max_block_expansion);
    var small: [4096]u8 = undefined;
    sentinel.fill(&small);
    try testing.expectError(
        error.BufferTooSmall,
        decompress(&golden.amplification_level9, &small),
    );
    // The target was filled with 0xff exactly to its cap; nothing past it.
    for (small) |byte| try testing.expectEqual(@as(u8, 0xff), byte);
}
