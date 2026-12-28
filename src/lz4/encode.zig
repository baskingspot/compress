//! LZ4 block and frame encoder. Entry points: `compressBlock`, the level and
//! history block forms, `compress`, `compressBuffered`, and `Writer`'s block
//! helper surface lives in `block_encode.zig` (private to the codec).
//!
//! The level-1 block finder follows pierrec/lz4's `internal/lz4block/block.go`:
//! one 64-bit load feeds hash checks at the cursor and the next two positions.
//! Frames write the standard LZ4 frame format (`docs/specs/lz4-frame-format.md`)
//! with XXH32 checksums, linked or independent blocks, and the reference's
//! one-shot block-size reduction and forced-independent rules.
//!
//! No heap allocation. The one-shot stack form dispatches on `block_size` to
//! per-size helpers so only the chosen block's staging and encoder scratch
//! are live; `compressBuffered` uses a caller-owned `Buffer`. `Writer.Buffer`
//! and `Reader.Buffer` live in their own modules.

const std = @import("std");
const assert = std.debug.assert;
const DefaultPrng = std.Random.DefaultPrng;
const testing = std.testing;

const fastmem = @import("fastmem");

const internal = @import("../internal/root.zig");
const sentinel = internal.sentinel;
const repeat = @import("../repeat.zig");
const block_encode = @import("block_encode.zig");
/// The frame format's match window: offset 65,536 cannot be encoded.
const window_size: usize = block_encode.window_size;
const common = @import("common.zig");
const writeInt = common.writeInt;
const decode = @import("decode.zig");
const frame = @import("frame.zig");
/// The encoder scratch size cap for one-shot frames: the largest standard
/// block (4 MiB).
const max_frame_block_size: usize = frame.max_frame_block_size;
const golden = @import("golden.zig");

/// Largest input the raw block encoders accept. This is the reference LZ4
/// maximum, chosen so `maxCompressedBlockLength` also fits a 32-bit `usize`.
pub const max_block_size: usize = block_encode.max_block_size;

/// Compressor output for a raw block: LZ4's `CompressBlockBound`,
/// `input_len + input_len / 255 + 16`. A `target` of this size makes
/// `compressBlock` infallible. `input_len` must be at most `max_block_size`
/// (asserted).
pub fn maxCompressedBlockLength(input_len: usize) usize {
    assert(input_len <= max_block_size);
    return input_len + input_len / 255 + 16;
}

/// The worst-case length of one one-shot frame for `input_len` source bytes:
/// `input_len + 8 * ceil(input_len / 65536) + 27`, saturating for overflowing
/// lengths. It covers a 19-byte header, 4-byte block headers and 4-byte block
/// checksums at the smallest declared block size (64 KB), the 4-byte EndMark,
/// and the 4-byte content checksum.
pub fn maxCompressedLength(input_len: usize) usize {
    const blocks = (input_len +| 65535) / 65536;
    return input_len +| blocks *| 8 +| 27;
}

/// The compression levels, named by the liblz4 frame/CLI scale.
///
/// `@"1"` is the fast block encoder: valid LZ4 with no promise of matching
/// liblz4's bytes. Levels 2-12 are byte-identical to liblz4 v1.10.0
/// `LZ4_compress_HC(level)` on independent blocks: `@"2"` is lz4mid,
/// `@"3"..@"9"` are hash chains with 4, 8, 16, 32, 64, 128, and 256 searches
/// (level 9 adds pattern analysis), and `@"10"..@"12"` are the optimal parser
/// (96, 512, and 16384 searches). Linked-block output is valid and decodes
/// everywhere but does not promise liblz4's streaming bytes.
pub const Level = enum(u8) {
    /// The fast block encoder (the existing pierrec-derived finder): class
    /// parity with liblz4's fast frame path, not byte parity.
    @"1" = 1,
    /// lz4mid, byte-pinned to liblz4 v1.10.0 `LZ4_compress_HC(2)`.
    @"2" = 2,
    /// Hash chain with 4 searches, byte-pinned to `LZ4_compress_HC(3)`.
    @"3" = 3,
    /// Hash chain with 8 searches, byte-pinned to `LZ4_compress_HC(4)`.
    @"4" = 4,
    /// Hash chain with 16 searches, byte-pinned to `LZ4_compress_HC(5)`.
    @"5" = 5,
    /// Hash chain with 32 searches, byte-pinned to `LZ4_compress_HC(6)`.
    @"6" = 6,
    /// Hash chain with 64 searches, byte-pinned to `LZ4_compress_HC(7)`.
    @"7" = 7,
    /// Hash chain with 128 searches, byte-pinned to `LZ4_compress_HC(8)`.
    @"8" = 8,
    /// Hash chain with 256 searches and pattern analysis, byte-pinned to
    /// `LZ4_compress_HC(9)` (the liblz4 default HC level).
    @"9" = 9,
    /// Optimal parser with 96 searches and a 64-byte target match length,
    /// byte-pinned to `LZ4_compress_HC(10)`.
    @"10" = 10,
    /// Optimal parser with 512 searches and a 128-byte target match length,
    /// byte-pinned to `LZ4_compress_HC(11)`.
    @"11" = 11,
    /// Optimal parser with 16384 searches, a 4096-byte target, and full
    /// updates (ultra), byte-pinned to `LZ4_compress_HC(12)`.
    @"12" = 12,

    /// The level for a numeric value, or `null` when this encoder does not
    /// implement it. A literal needs no conversion.
    pub fn fromInt(number: u8) ?Level {
        return std.enums.fromInt(Level, number);
    }
};

/// The frame block size IDs (`"Frame Descriptor — Block Maximum Size"`).
pub const BlockSize = enum(u3) {
    @"64KB" = 4,
    @"256KB" = 5,
    @"1MB" = 6,
    @"4MB" = 7,

    /// The declared block maximum in bytes (65,536, 262,144, 1,048,576, or
    /// 4,194,304).
    pub fn bytes(self: BlockSize) usize {
        return frame.blockSizeBytes(blockSizeId(self)) orelse unreachable;
    }
};

/// The numeric Block MaxSize ID of `block_size` (4..7).
fn blockSizeId(block_size: BlockSize) u8 {
    return switch (block_size) {
        .@"64KB" => 4,
        .@"256KB" => 5,
        .@"1MB" => 6,
        .@"4MB" => 7,
    };
}

/// Encoder configuration. `.{}` is the default: level 1, 64 KB independent
/// blocks, content checksum on, no block checksum, content size stored by the
/// one-shot encoder. `Writer` always omits the content size (it cannot know
/// the length ahead of time).
// ast-grep-ignore: public-struct-field-default -- options bag: call sites override one knob
pub const Options = struct {
    /// The compression level (the frame/CLI scale).
    level: Level = .@"1",
    /// The frame's declared block maximum and block split size.
    block_size: BlockSize = .@"64KB",
    /// Link blocks: `true` clears B.Indep so later blocks may reference
    /// earlier frames' last 64 KiB. A one-shot frame that fits one block
    /// forces independent blocks regardless, matching liblz4.
    linked_blocks: bool = false,
    /// Set B.Checksum: a 4-byte XXH32 of each raw block follows its data.
    block_checksum: bool = false,
    /// Set C.Checksum: a 4-byte XXH32 of the decoded content follows EndMark.
    content_checksum: bool = true,
    /// One-shot only: write the C.Size field (8-byte decoded length) when the
    /// source is non-empty. A zero-length source omits the flag, matching
    /// liblz4.
    store_content_size: bool = true,
};

/// The shared encoder scratch for one-shot frames: a 4 MiB block staging
/// region and the encoder state. Its contents are unspecified after a call.
pub const Buffer = struct {
    scratch: [max_frame_block_size]u8,
    state: block_encode.EncodeState,
};

/// Map a public level onto the block encoder's parameters.
fn paramsFor(level: Level) block_encode.Params {
    return block_encode.paramsForLevel(@backingInt(level));
}

/// Compress `source` into `target` as one complete LZ4 frame and return its
/// length.
///
/// The frame is deterministic: header, blocks of at most the effective block
/// size, EndMark, and optional checksums. It emulates liblz4's
/// `LZ4F_compressFrame`: the block size ID is reduced to the smallest standard
/// size fitting the source, a source that fits one block forces independent
/// blocks, the content size is written only for a non-empty source when
/// `options.store_content_size` is set, and a block that does not compress
/// strictly smaller than its source is stored uncompressed. At levels 2-12 the
/// bytes match liblz4 v1.10.0 for equal preferences on independent blocks;
/// level 1 is class parity only.
///
/// Returns `error.BufferTooSmall` when `target` cannot hold the resulting
/// frame; `maxCompressedLength(source.len)` is always enough. `source` and
/// `target` must not overlap. The stack form puts one block staging region and
/// the encoder state on the stack (about 384 KiB for 64 KB blocks, 584 KiB for
/// 256 KB, 1.3 MiB for 1 MB, and 4.3 MiB for 4 MB); use `compressBuffered` in
/// constrained threads. Does not allocate.
pub fn compress(
    source: []const u8,
    target: []u8,
    options: Options,
) error{BufferTooSmall}!usize {
    return switch (options.block_size) {
        .@"64KB" => compressStack(64 * 1024, source, target, options),
        .@"256KB" => compressStack(256 * 1024, source, target, options),
        .@"1MB" => compressStack(1024 * 1024, source, target, options),
        .@"4MB" => compressStack(4 * 1024 * 1024, source, target, options),
    };
}

/// The per-size stack frame: only the selected block size's staging array is
/// live, so a 64 KB call does not reserve the 4 MiB block's frame.
noinline fn compressStack(
    comptime block_bytes: usize,
    source: []const u8,
    target: []u8,
    options: Options,
) error{BufferTooSmall}!usize {
    var scratch: [block_bytes]u8 = undefined;
    var state: block_encode.EncodeState = undefined;
    return compressFrame(source, target, options, &scratch, &state);
}

/// As `compress`, with the block staging and encoder state in the caller's
/// `buffer` instead of on the stack. Allocates nothing.
pub fn compressBuffered(
    source: []const u8,
    target: []u8,
    buffer: *Buffer,
    options: Options,
) error{BufferTooSmall}!usize {
    return compressFrame(source, target, options, buffer.scratch[0..], &buffer.state);
}

/// liblz4's `LZ4F_optimalBSID`: the smallest standard block size ID whose
/// maximum holds `src_len`, never above the requested ID.
fn optimalBlockSizeId(requested: u8, src_len: usize) u8 {
    var proposed: u8 = 4;
    var max_block: usize = 64 * 1024;
    while (requested > proposed) {
        if (src_len <= max_block) return proposed;
        proposed += 1;
        max_block <<= 2;
    }
    return requested;
}

/// One-shot frame encode over caller scratch; `scratch` holds at least the
/// effective block size and `state` is the encoder scratch.
fn compressFrame(
    source: []const u8,
    target: []u8,
    options: Options,
    scratch: []u8,
    state: *block_encode.EncodeState,
) error{BufferTooSmall}!usize {
    const effective_id = optimalBlockSizeId(blockSizeId(options.block_size), source.len);
    const effective_block_size = frame.blockSizeBytes(effective_id) orelse unreachable;
    assert(scratch.len >= effective_block_size);

    const forced_independent = source.len <= effective_block_size;
    const block_independent = forced_independent or !options.linked_blocks;
    const content_size: ?u64 = if (options.store_content_size and source.len != 0)
        @intCast(source.len)
    else
        null;
    const header: frame.Header = .{
        .block_independent = block_independent,
        .block_checksum = options.block_checksum,
        .content_size = content_size,
        .content_checksum = options.content_checksum,
        .dict_id = null,
        .block_size_id = effective_id,
        .block_max_size = effective_block_size,
    };
    var header_bytes: [frame.max_header_len]u8 = undefined;
    const header_len = frame.writeHeader(&header_bytes, header);
    if (target.len < header_len) return error.BufferTooSmall;
    fastmem.copy(u8, target[0..header_len], header_bytes[0..header_len]);

    const params = paramsFor(options.level);
    var written: usize = header_len;
    var at: usize = 0;
    while (at < source.len) {
        const block_len = @min(effective_block_size, source.len - at);
        const block = source[at..][0..block_len];
        const history_len = if (block_independent) 0 else @min(at, window_size);
        const history = source[at - history_len ..][0..history_len];
        written = try emitFrameBlock(
            target,
            written,
            block,
            history,
            options,
            scratch,
            params,
            state,
        );
        at += block_len;
    }

    const footer_len = 4 + (if (options.content_checksum) @as(usize, 4) else 0);
    if (target.len - written < footer_len) return error.BufferTooSmall;
    frame.writeEndMark(target[written..]);
    written += 4;
    if (options.content_checksum) {
        writeInt(u32, target[written..][0..4], frame.contentChecksum(source));
        written += 4;
    }
    return written;
}

/// Compress one frame data block and append its header, stored bytes, and
/// optional block checksum to `target[written..]`. A block that does not
/// compress strictly smaller than its source is stored uncompressed, matching
/// `LZ4F_makeBlock`'s `srcSize - 1` destination cap.
fn emitFrameBlock(
    target: []u8,
    written: usize,
    block: []const u8,
    history: []const u8,
    options: Options,
    scratch: []u8,
    params: block_encode.Params,
    state: *block_encode.EncodeState,
) error{BufferTooSmall}!usize {
    var compressed_len: usize = 0;
    var is_compressed = false;
    if (block.len > 1) {
        const cap = block.len - 1;
        if (block_encode.compressBlock(block, scratch[0..cap], history, params, state)) |length| {
            if (length < block.len) {
                compressed_len = length;
                is_compressed = true;
            }
        } else |err| switch (err) {
            error.BufferTooSmall => {},
        }
    }
    const stored: []const u8 = if (is_compressed)
        scratch[0..compressed_len]
    else
        block;
    const checksum_len: usize = if (options.block_checksum) 4 else 0;
    if (target.len - written < 4 + stored.len + checksum_len) return error.BufferTooSmall;
    frame.writeBlockHeader(
        target[written..],
        if (is_compressed) .compressed else .uncompressed,
        @intCast(stored.len),
    );
    var out_at = written + 4;
    fastmem.copy(u8, target[out_at..][0..stored.len], stored);
    out_at += stored.len;
    if (options.block_checksum) {
        writeInt(u32, target[out_at..][0..4], frame.blockChecksum(stored));
        out_at += 4;
    }
    return out_at;
}

/// Compress one raw LZ4 block into `target` and return the length.
///
/// Level 1 is the fast block encoder and produces the bytes `compressBlock`
/// does. `target` of `maxCompressedBlockLength(source.len)` always fits; a
/// smaller target may return `error.BufferTooSmall`. `source.len` must be at
/// most `max_block_size` (asserted). `source` and `target` must not overlap.
/// Does not allocate.
pub fn compressBlockLevel(
    source: []const u8,
    target: []u8,
    level: Level,
) error{BufferTooSmall}!usize {
    assert(source.len <= max_block_size);
    var state: block_encode.EncodeState = undefined;
    return block_encode.compressBlock(source, target, &.{}, paramsFor(level), &state);
}

/// Compress one raw LZ4 block with linked history and return the length.
/// Matches may reach into the last 64 KiB of `history` (offsets are at most
/// 65,535). For level 1 with an empty history the bytes equal `compressBlock`.
/// The produced block decodes with `decode.decompressBlockWithHistory` and
/// the same history. `source.len` must be at most `max_block_size`
/// (asserted). Does not allocate.
pub fn compressBlockWithHistory(
    source: []const u8,
    target: []u8,
    history: []const u8,
    level: Level,
) error{BufferTooSmall}!usize {
    assert(source.len <= max_block_size);
    var state: block_encode.EncodeState = undefined;
    return block_encode.compressBlock(source, target, history, paramsFor(level), &state);
}

/// Compress `source` into `target` as one raw LZ4 block and return the bytes
/// written. The block carries no decoded length or framing.
///
/// `source.len` must be at most `max_block_size` (asserted). Returns
/// `error.BufferTooSmall` if `target` cannot hold the result. A `target` of
/// `maxCompressedBlockLength(source.len)` bytes always can. `source` and
/// `target` must not overlap. Uses about 136 KiB of stack and does not
/// allocate. The output is valid LZ4 but need not match another encoder's
/// bytes.
pub fn compressBlock(source: []const u8, target: []u8) error{BufferTooSmall}!usize {
    assert(source.len <= max_block_size);
    var state: block_encode.EncodeState = undefined;
    return block_encode.compressBlock(source, target, &.{}, block_encode.paramsForLevel(1), &state);
}

fn runExpectEncoderBlock(input: []const u8, block: []const u8) void {
    golden.expectEncoderBlock(input, block) catch |err| {
        std.debug.panic("encoder block is invalid: {s}", .{@errorName(err)});
    };
}

fn roundTrip(input: []const u8) !void {
    const bound = maxCompressedBlockLength(input.len);
    const compressed = try testing.allocator.alloc(u8, bound);
    defer testing.allocator.free(compressed);
    const compressed_len = try compressBlock(input, compressed);
    try testing.expect(compressed_len <= bound);
    try golden.expectEncoderBlock(input, compressed[0..compressed_len]);

    const decoded = try testing.allocator.alloc(u8, input.len);
    defer testing.allocator.free(decoded);
    const decoded_len = try decode.decompressBlock(compressed[0..compressed_len], decoded);
    try testing.expectEqual(input.len, decoded_len);
    try testing.expectEqualSlices(u8, input, decoded);
}

test "encode: empty and short inputs are final literals" {
    // docs/specs/lz4-block-format.md, End of block conditions §2 and §3.
    inline for (.{ 0, 1, 4, 5, 12, 13 }) |len| {
        const input = repeat.repeatString("a", len);
        var target: [maxCompressedBlockLength(12)]u8 = undefined;
        const written = try compressBlock(input, &target);
        try testing.expectEqual(@as(usize, 1 + len), written);
        try testing.expectEqual(@as(u8, @intCast(len << 4)), target[0]);
        try roundTrip(input);
    }
}

test "encode hc: tiny inputs are final literals at levels 2-12" {
    // docs/specs/lz4-block-format.md, End of block conditions §2 and §3: with
    // fewer than 12 bytes no match can start, so every strategy emits one
    // literal token.
    inline for (.{ 0, 1, 4, 5, 12 }) |len| {
        const input = repeat.repeatString("a", len);
        var target: [maxCompressedBlockLength(12)]u8 = undefined;
        for (2..13) |lv| {
            const level: Level = Level.fromInt(@intCast(lv)).?;
            const written = try compressBlockLevel(input, &target, level);
            try testing.expectEqual(@as(usize, 1 + len), written);
            try testing.expectEqual(@as(u8, @intCast(len << 4)), target[0]);
            try testing.expectEqualSlices(u8, input, target[1..written]);
        }
    }
}

test "encode: repetitive and incompressible inputs round-trip" {
    try roundTrip(repeat.repeatString("the quick brown fox", 1000));
    var random: [64 * 1024]u8 = undefined;
    var rng: DefaultPrng = .init(0xC0FFEE);
    rng.random().bytes(&random);
    try roundTrip(&random);
}

test "encode: the 13, 16, and 64 KiB boundaries round-trip" {
    inline for (.{
        13,
        14,
        15,
        16,
        17,
        16 * 1024 - 1,
        16 * 1024,
        16 * 1024 + 1,
        64 * 1024 - 1,
        64 * 1024,
        64 * 1024 + 1,
    }) |len| {
        const input = try testing.allocator.alloc(u8, len);
        defer testing.allocator.free(input);
        for (input, 0..) |*byte, i| byte.* = @truncate(i *% 31 +% i / 97);
        try roundTrip(input);
    }
}

test "encode: the three-position scan preserves the last-match margin" {
    // docs/specs/lz4-block-format.md, End of block conditions §3.
    try roundTrip("baaabbaaaabbabaa");
}

test "encode: a mismatch tail keeps the match cursor paired" {
    try roundTrip(" allocat allocator, for b");
}

test "encode: a repetitive input compresses to a small block" {
    const input = repeat.repeatString("the quick brown fox jumps over the lazy dog. ", 2000);
    var target: [maxCompressedBlockLength(input.len)]u8 = undefined;
    const written = try compressBlock(input, &target);
    try testing.expect(written * 50 <= input.len);
    runExpectEncoderBlock(input, target[0..written]);
}

test "encode: a match points into the previous 64 KiB segment" {
    const noise_len = 64 * 1024;
    const repeat_len = 4 * 1024;
    var input: [noise_len + repeat_len]u8 = undefined;
    var rng: DefaultPrng = .init(0x5E6);
    rng.random().bytes(input[0..noise_len]);
    fastmem.copy(
        u8,
        input[noise_len..][0..repeat_len],
        input[noise_len - repeat_len ..][0..repeat_len],
    );
    var target: [maxCompressedBlockLength(input.len)]u8 = undefined;
    const written = try compressBlock(&input, &target);
    runExpectEncoderBlock(&input, target[0..written]);
    try testing.expect(try golden.crossesSegment(target[0..written]));
}

test "encode: matches work beyond the first 64 KiB" {
    const input = repeat.repeatString("a journal record with repeated fields. ", 4000);
    try testing.expect(input.len > 2 * window_size);
    try roundTrip(input);
}

test "encode: maxCompressedBlockLength covers the literal form" {
    const lengths = [_]usize{ 0, 1, 14, 15, 16, 254, 255, 270, 4096, 65536, 65537 };
    var source: [65537]u8 = undefined;
    var target: [maxCompressedBlockLength(source.len)]u8 = undefined;
    for (lengths) |len| {
        var rng: DefaultPrng = .init(0xB0A7 +% len);
        rng.random().bytes(source[0..len]);
        const written = try compressBlock(source[0..len], &target);
        try testing.expect(written <= maxCompressedBlockLength(len));
        if (len < 14) try testing.expectEqual(1 + len, written);
    }
}

test "encode: a short target reports BufferTooSmall" {
    const input = repeat.repeatString("abcdefgh", 100);
    var target: [maxCompressedBlockLength(input.len)]u8 = undefined;
    const written = try compressBlock(input, &target);
    inline for (.{ 0, 1 }) |cap| {
        try testing.expectError(error.BufferTooSmall, compressBlock(input, target[0..cap]));
    }
    try testing.expectError(
        error.BufferTooSmall,
        compressBlock(input, target[0 .. written - 1]),
    );
}

test "encode: level 1 dispatch matches compressBlock" {
    const input = repeat.repeatString("level one block bytes. ", 200);
    var first: [maxCompressedBlockLength(input.len)]u8 = undefined;
    var second: [maxCompressedBlockLength(input.len)]u8 = undefined;
    const a = try compressBlock(input, &first);
    const b = try compressBlockLevel(input, &second, .@"1");
    try testing.expectEqualSlices(u8, first[0..a], second[0..b]);
    try testing.expectEqual(@as(?Level, .@"1"), Level.fromInt(1));
    try testing.expectEqual(@as(?Level, .@"2"), Level.fromInt(2));
    try testing.expectEqual(@as(?Level, .@"10"), Level.fromInt(10));
    try testing.expectEqual(@as(?Level, .@"12"), Level.fromInt(12));
    try testing.expectEqual(@as(?Level, null), Level.fromInt(13));
}

test "encode: history-aware block encode round-trips with history" {
    // docs/specs/lz4-block-format.md, "Compressed block format": a linked
    // block's matches may reference the preceding history within 65,535 bytes.
    const gpa = testing.allocator;
    const history = "the quick brown fox jumps over the lazy dog. ";
    const input_len = 4096;
    const input = try gpa.alloc(u8, input_len);
    defer gpa.free(input);
    for (input, 0..) |*byte, i| byte.* = history[i % history.len];

    // Empty history produces the same bytes as compressBlock.
    var first: [maxCompressedBlockLength(input_len)]u8 = undefined;
    var second: [maxCompressedBlockLength(input_len)]u8 = undefined;
    const direct_len = try compressBlock(input, &first);
    const empty_len = try compressBlockWithHistory(input, &second, "", .@"1");
    try testing.expectEqualSlices(u8, first[0..direct_len], second[0..empty_len]);

    const block_len = try compressBlockWithHistory(input, &second, history, .@"1");
    try testing.expect(block_len < input.len / 2);
    const out = try gpa.alloc(u8, input.len + @as(usize, sentinel.len));
    defer gpa.free(out);
    sentinel.fill(out);
    const written = try decode.decompressBlockWithHistory(
        second[0..block_len],
        out[0..input.len],
        history,
    );
    try testing.expectEqual(input.len, written);
    try testing.expectEqualSlices(u8, input, out[0..written]);
    try sentinel.expect(out, written);
}

/// Decode `frame_bytes` into a fresh exact-size buffer and assert `want`.
fn expectFrameRoundTrip(frame_bytes: []const u8, want: []const u8) !void {
    const gpa = testing.allocator;
    const out = try gpa.alloc(u8, want.len + @as(usize, sentinel.len));
    defer gpa.free(out);
    sentinel.fill(out);
    const n = try decode.decompress(frame_bytes, out[0..want.len]);
    try testing.expectEqual(want.len, n);
    try testing.expectEqualSlices(u8, want, out[0..n]);
    try sentinel.expect(out, n);
}

test "encode frame: the empty frame is the CLI's default empty frame" {
    // docs/specs/lz4-frame-format.md, "General Structure of LZ4 Frame format",
    // "Frame Descriptor — Content checksum flag", "Data Blocks — EndMark":
    // empty input omits the content size flag (liblz4 cannot emit it with 0)
    // and writes header + EndMark + empty content checksum.
    var target: [maxCompressedLength(0)]u8 = undefined;
    const n = try compress("", &target, .{});
    const expected = "\x04\x22\x4d\x18\x64\x40\xa7\x00\x00\x00\x00\x05\x5d\xcc\x02";
    try testing.expectEqual(@as(usize, expected.len), n);
    try testing.expectEqualSlices(u8, expected, target[0..n]);
    try expectFrameRoundTrip(target[0..n], "");
}

test "encode frame: option flags and block sizes round-trip" {
    // docs/specs/lz4-frame-format.md, "Frame Descriptor" FLG flags and
    // "Block Maximum Size"; every option combination decodes back exactly.
    const gpa = testing.allocator;
    const source = try gpa.alloc(u8, 200_000);
    defer gpa.free(source);
    for (source, 0..) |*byte, i| byte.* = @truncate(i *% 31 +% i / 97);
    const bound = maxCompressedLength(source.len);
    const out = try gpa.alloc(u8, bound);
    defer gpa.free(out);
    const blocks = [_]BlockSize{ .@"64KB", .@"256KB", .@"1MB", .@"4MB" };
    const flags = [_]bool{ false, true };
    for (blocks) |block_size| {
        for (flags) |linked| {
            for (flags) |block_crc| {
                for (flags) |content_crc| {
                    for (flags) |store_size| {
                        const options: Options = .{
                            .level = .@"1",
                            .block_size = block_size,
                            .linked_blocks = linked,
                            .block_checksum = block_crc,
                            .content_checksum = content_crc,
                            .store_content_size = store_size,
                        };
                        const n = try compress(source, out, options);
                        try testing.expect(n <= bound);
                        try expectFrameRoundTrip(out[0..n], source);
                    }
                }
            }
        }
    }
}

test "encode frame: optimal block size ID and forced independence" {
    // docs/specs/lz4-frame-format.md, "Frame Descriptor — Block Maximum Size"
    // and "Block Independence flag": liblz4's LZ4F_compressFrame reduces the
    // requested ID to fit the source and forces independent single-block
    // frames.
    const gpa = testing.allocator;
    const source = try gpa.alloc(u8, 180_000);
    defer gpa.free(source);
    fastmem.set(u8, source, 'x');
    const out = try gpa.alloc(u8, maxCompressedLength(source.len));
    defer gpa.free(out);

    // 180 KB requested as 4 MB reduces to 256 KB (ID 5) and fits one block,
    // so linked_blocks is overridden to independent.
    const n = try compress(source, out, .{
        .block_size = .@"4MB",
        .linked_blocks = true,
        .content_checksum = false,
        .store_content_size = false,
    });
    const header = try frame.parseHeader(out[0..n]);
    try testing.expectEqual(@as(u8, 5), header.block_size_id);
    try testing.expectEqual(@as(usize, 256 * 1024), header.block_max_size);
    try testing.expect(header.block_independent);
    try testing.expectEqual(@as(?u64, null), header.content_size);
    try expectFrameRoundTrip(out[0..n], source);

    // Over 64 KB at the 64 KB setting is linked when requested: multiple
    // blocks, B.Indep clear, content size present.
    const linked_len = try compress(source, out, .{
        .block_size = .@"64KB",
        .linked_blocks = true,
        .content_checksum = false,
    });
    const linked_header = try frame.parseHeader(out[0..linked_len]);
    try testing.expectEqual(@as(u8, 4), linked_header.block_size_id);
    try testing.expect(!linked_header.block_independent);
    try testing.expectEqual(@as(?u64, 180_000), linked_header.content_size);
    try expectFrameRoundTrip(out[0..linked_len], source);
}

test "encode frame: linked blocks round-trip across block boundaries" {
    // docs/specs/lz4-frame-format.md, "Frame Descriptor — Block Independence
    // flag": linked blocks reference the previous 64 KiB of output. The
    // repeated shape makes cross-block matches likely.
    const gpa = testing.allocator;
    const phrase = "the quick brown fox jumps over the lazy dog. ";
    const source = try gpa.alloc(u8, 3 * 64 * 1024 + 17);
    defer gpa.free(source);
    for (source, 0..) |*byte, i| byte.* = phrase[i % phrase.len];
    const bound = maxCompressedLength(source.len);
    const out = try gpa.alloc(u8, bound);
    defer gpa.free(out);
    const block_choices = [_]BlockSize{ .@"64KB", .@"256KB" };
    for (block_choices) |block_size| {
        const n = try compress(source, out, .{
            .block_size = block_size,
            .linked_blocks = source.len > block_size.bytes(),
            .content_checksum = true,
            .block_checksum = true,
        });
        try testing.expect(n <= bound);
        try expectFrameRoundTrip(out[0..n], source);
    }
}

test "encode frame: maxCompressedLength bounds every block size" {
    // docs/specs/lz4-frame-format.md, "Data Blocks — Block Size": worst-case
    // stored blocks with headers and block checksums fit the bound.
    const gpa = testing.allocator;
    const lengths = [_]usize{ 0, 1, 65535, 65536, 65537, 262144, 262145 };
    const blocks = [_]BlockSize{ .@"64KB", .@"256KB", .@"1MB", .@"4MB" };
    for (lengths) |len| {
        const source = try gpa.alloc(u8, len);
        defer gpa.free(source);
        var rng: DefaultPrng = .init(0x5EED +% len);
        rng.random().bytes(source);
        const bound = maxCompressedLength(len);
        const out = try gpa.alloc(u8, bound);
        defer gpa.free(out);
        for (blocks) |block_size| {
            const options: Options = .{
                .block_size = block_size,
                .block_checksum = true,
                .content_checksum = true,
                .store_content_size = true,
                .linked_blocks = true,
            };
            const n = try compress(source, out, options);
            try testing.expect(n <= bound);
        }
    }
}

test "encode frame: compressBuffered matches compress and Buffer pins its size" {
    const gpa = testing.allocator;
    const source = repeat.repeatString("buffered one-shot frame. ", 3000);
    const bound = maxCompressedLength(source.len);
    const first = try gpa.alloc(u8, bound);
    defer gpa.free(first);
    const second = try gpa.alloc(u8, bound);
    defer gpa.free(second);
    const buffer = try gpa.create(Buffer);
    defer gpa.destroy(buffer);
    const options: Options = .{ .block_size = .@"64KB", .block_checksum = true };
    const a = try compress(source, first, options);
    const b = try compressBuffered(source, second, buffer, options);
    try testing.expectEqual(a, b);
    try testing.expectEqualSlices(u8, first[0..a], second[0..b]);
    try testing.expectEqual(@as(usize, 4_522_040), @sizeOf(Buffer));
}

test "encode frame: a short target reports BufferTooSmall without overrun" {
    const gpa = testing.allocator;
    const source = repeat.repeatString("short target frame. ", 200);
    const full = try gpa.alloc(u8, maxCompressedLength(source.len));
    defer gpa.free(full);
    const n = try compress(source, full, .{});
    const guarded = try gpa.alloc(u8, full.len + @as(usize, sentinel.len));
    defer gpa.free(guarded);
    const caps = [_]usize{ 0, 1, 7, 8, n / 2, n - 1 };
    for (caps) |cap| {
        sentinel.fill(guarded);
        try testing.expectError(error.BufferTooSmall, compress(source, guarded[0..cap], .{}));
        for (guarded[cap..], cap..) |byte, i| {
            try testing.expectEqual(sentinel.at(i), byte);
        }
    }
}

test "encode frame: maxCompressedLength is the documented bound" {
    // D8's frame bound: input_len + 8 * ceil(input_len / 65536) + 27,
    // saturating at usize max.
    inline for (.{ 0, 1, 65535, 65536, 65537, 131072, 262145, 1_000_000 }) |len| {
        const blocks = (len + 65535) / 65536;
        try testing.expectEqual(len + 8 * blocks + 27, maxCompressedLength(len));
    }
    try testing.expectEqual(std.math.maxInt(usize), maxCompressedLength(std.math.maxInt(usize)));

    // The bound covers worst-case stored blocks with block checksums at every
    // block size and level.
    const gpa = testing.allocator;
    const source = try gpa.alloc(u8, 65536);
    defer gpa.free(source);
    var rng: DefaultPrng = .init(0xBEEF);
    rng.random().bytes(source);
    const bound = maxCompressedLength(source.len);
    const out = try gpa.alloc(u8, bound);
    defer gpa.free(out);
    const blocks = [_]BlockSize{ .@"64KB", .@"256KB", .@"1MB", .@"4MB" };
    for (blocks) |block_size| {
        for (2..13) |lv| {
            const level: Level = Level.fromInt(@intCast(lv)).?;
            const n = try compress(source, out, .{
                .level = level,
                .block_size = block_size,
                .block_checksum = true,
                .store_content_size = true,
            });
            try testing.expect(n <= bound);
            try expectFrameRoundTrip(out[0..n], source);
        }
    }
}

test "encode frame: Level.fromInt and BlockSize bytes" {
    try testing.expectEqual(@as(usize, 64 * 1024), BlockSize.@"64KB".bytes());
    try testing.expectEqual(@as(usize, 256 * 1024), BlockSize.@"256KB".bytes());
    try testing.expectEqual(@as(usize, 1024 * 1024), BlockSize.@"1MB".bytes());
    try testing.expectEqual(@as(usize, 4 * 1024 * 1024), BlockSize.@"4MB".bytes());
    try testing.expectEqual(@as(?Level, null), Level.fromInt(0));
    try testing.expectEqual(@as(?Level, null), Level.fromInt(255));
}

const two64 =
    "\x61\x61\x61\x62\x62\x61\x62\x61\x61\x61\x61\x62\x62\x62\x61\x61\x62\x62\x62\x62" ++
    "\x61\x61\x62\x61\x61\x61\x61\x62\x62\x62\x62\x61\x62\x62\x61\x61\x62\x62\x61\x61" ++
    "\x62\x62\x61\x62\x62\x61\x61\x61\x61\x61\x61\x61\x61\x61\x61\x62\x61\x62\x62\x61" ++
    "\x62\x61\x62\x61";
const two64_l2 =
    "\x81\x61\x61\x61\x62\x62\x61\x62\x61\x08\x00\x11\x62\x05\x00\x00\x06\x00\x03\x10" ++
    "\x00\x10\x62\x1d\x00\x04\x04\x00\x00\x07\x00\x04\x02\x00\x90\x62\x61\x62\x62\x61" ++
    "\x62\x61\x62\x61";
const two64_l3 =
    "\x81\x61\x61\x61\x62\x62\x61\x62\x61\x08\x00\x11\x62\x05\x00\x00\x06\x00\x03\x10" ++
    "\x00\x10\x62\x1d\x00\x04\x04\x00\x00\x07\x00\x04\x01\x00\x90\x62\x61\x62\x62\x61" ++
    "\x62\x61\x62\x61";
const two64_l10 =
    "\x81\x61\x61\x61\x62\x62\x61\x62\x61\x08\x00\x11\x62\x05\x00\x25\x62\x61\x10\x00" ++
    "\x10\x62\x1d\x00\x04\x04\x00\x00\x07\x00\x04\x01\x00\x90\x62\x61\x62\x62\x61\x62" ++
    "\x61\x62\x61";
const text128_l2 =
    "\xf0\x10\x74\x68\x65\x20\x71\x75\x69\x63\x6b\x20\x62\x72\x6f\x77\x6e\x20\x66\x6f" ++
    "\x78\x20\x6a\x75\x6d\x70\x73\x20\x6f\x76\x65\x72\x20\x1f\x00\xf1\x05\x6c\x61\x7a" ++
    "\x79\x20\x64\x6f\x67\x2e\x20\x61\x6e\x64\x20\x61\x67\x61\x69\x6e\x2c\x19\x00\x0f" ++
    "\x38\x00\x2c\x50\x72\x6f\x77\x6e\x20";
const text128_l3 =
    "\xf0\x10\x74\x68\x65\x20\x71\x75\x69\x63\x6b\x20\x62\x72\x6f\x77\x6e\x20\x66\x6f" ++
    "\x78\x20\x6a\x75\x6d\x70\x73\x20\x6f\x76\x65\x72\x20\x1f\x00\xff\x06\x6c\x61\x7a" ++
    "\x79\x20\x64\x6f\x67\x2e\x20\x61\x6e\x64\x20\x61\x67\x61\x69\x6e\x2c\x20\x38\x00" ++
    "\x30\x50\x72\x6f\x77\x6e\x20";
const text128_frame_l9 =
    "\x04\x22\x4d\x18\x6c\x40\x80\x00\x00\x00\x00\x00\x00\x00\xc6\x43\x00\x00\x00\xf0" ++
    "\x10\x74\x68\x65\x20\x71\x75\x69\x63\x6b\x20\x62\x72\x6f\x77\x6e\x20\x66\x6f\x78" ++
    "\x20\x6a\x75\x6d\x70\x73\x20\x6f\x76\x65\x72\x20\x1f\x00\xff\x06\x6c\x61\x7a\x79" ++
    "\x20\x64\x6f\x67\x2e\x20\x61\x6e\x64\x20\x61\x67\x61\x69\x6e\x2c\x20\x38\x00\x30" ++
    "\x50\x72\x6f\x77\x6e\x20\x00\x00\x00\x00\xdd\xa1\x64\xd1";

test "encode hc: levels 2-12 match liblz4 v1.10.0 block vectors" {
    // docs/specs/lz4-block-format.md, "Compressed block format": the block
    // bytes are pinned to liblz4 v1.10.0 `LZ4_compress_HC(level)`.
    var two_input: [two64.len]u8 = undefined;
    internal.constant.copyInto(two64, &two_input);
    var two_out: [maxCompressedBlockLength(two64.len)]u8 = undefined;
    for (2..13) |lv| {
        const level: Level = Level.fromInt(@intCast(lv)).?;
        const n = try compressBlockLevel(&two_input, &two_out, level);
        const want = if (lv == 2) two64_l2 else if (lv <= 9) two64_l3 else two64_l10;
        try testing.expectEqualSlices(u8, want, two_out[0..n]);
        try golden.expectEncoderBlock(&two_input, two_out[0..n]);
    }

    const phrase = "the quick brown fox jumps over the lazy dog. and again, ";
    var text_input: [128]u8 = undefined;
    for (&text_input, 0..) |*byte, i| byte.* = phrase[i % phrase.len];
    var text_out: [maxCompressedBlockLength(text_input.len)]u8 = undefined;
    for (2..13) |lv| {
        const level: Level = Level.fromInt(@intCast(lv)).?;
        const n = try compressBlockLevel(&text_input, &text_out, level);
        const want = switch (lv) {
            2 => text128_l2,
            else => text128_l3,
        };
        try testing.expectEqualSlices(u8, want, text_out[0..n]);
        try golden.expectEncoderBlock(&text_input, text_out[0..n]);
    }
}

test "encode hc: level 9 and 12 frame bytes match liblz4 v1.10.0" {
    // docs/specs/lz4-frame-format.md, "Frame Descriptor", "Data Blocks", and
    // "General Structure — Content Checksum". Requesting 4 MB for a 128-byte
    // source must reduce to 64 KB and force independent blocks, giving the
    // exact liblz4 LZ4F_compressFrame bytes.
    const phrase = "the quick brown fox jumps over the lazy dog. and again, ";
    var source: [128]u8 = undefined;
    for (&source, 0..) |*byte, i| byte.* = phrase[i % phrase.len];
    var target: [maxCompressedLength(source.len)]u8 = undefined;
    for ([_]Level{ .@"9", .@"12" }) |level| {
        const n = try compress(&source, &target, .{ .level = level });
        try testing.expectEqualSlices(u8, text128_frame_l9, target[0..n]);

        const other = try compress(&source, &target, .{
            .level = level,
            .block_size = .@"4MB",
            .linked_blocks = true,
        });
        try testing.expectEqual(n, other);
        try testing.expectEqualSlices(u8, text128_frame_l9, target[0..other]);
        try expectFrameRoundTrip(target[0..other], &source);
    }
}

test "encode hc: levels 2-12 blocks and frames round-trip at every option" {
    // docs/specs/lz4-block-format.md, "Compressed block format" and
    // docs/specs/lz4-frame-format.md, "Frame Descriptor" flags.
    const gpa = testing.allocator;
    const phrase = "the quick brown fox jumps over the lazy dog. ";
    const len = 70_000;
    const source = try gpa.alloc(u8, len);
    defer gpa.free(source);
    for (source, 0..) |*byte, i| byte.* = phrase[i % phrase.len];
    const block_out = try gpa.alloc(u8, maxCompressedBlockLength(len));
    defer gpa.free(block_out);
    const frame_out = try gpa.alloc(u8, maxCompressedLength(len));
    defer gpa.free(frame_out);
    const decoded = try gpa.alloc(u8, len + @as(usize, sentinel.len));
    defer gpa.free(decoded);

    const history = phrase;
    for (2..13) |lv| {
        const level: Level = Level.fromInt(@intCast(lv)).?;
        const n = try compressBlockLevel(source, block_out, level);
        try golden.expectEncoderBlock(source, block_out[0..n]);
        sentinel.fill(decoded);
        const dn = try decode.decompressBlock(block_out[0..n], decoded[0..len]);
        try testing.expectEqual(len, dn);
        try testing.expectEqualSlices(u8, source, decoded[0..dn]);
        try sentinel.expect(decoded, dn);

        const linked_len = try compressBlockWithHistory(source, block_out, history, level);
        sentinel.fill(decoded);
        const ldn = try decode.decompressBlockWithHistory(
            block_out[0..linked_len],
            decoded[0..len],
            history,
        );
        try testing.expectEqual(len, ldn);
        try testing.expectEqualSlices(u8, source, decoded[0..ldn]);
        try sentinel.expect(decoded, ldn);

        const independent = try compress(source, frame_out, .{
            .level = level,
            .block_checksum = true,
        });
        try testing.expect(independent <= maxCompressedLength(len));
        try expectFrameRoundTrip(frame_out[0..independent], source);

        const linked = try compress(source, frame_out, .{
            .level = level,
            .linked_blocks = true,
            .block_checksum = true,
        });
        try testing.expect(linked <= maxCompressedLength(len));
        try expectFrameRoundTrip(frame_out[0..linked], source);
    }
}

test "encode frame: block sizes and levels round-trip 1-byte and boundary inputs" {
    const gpa = testing.allocator;
    const lengths = [_]usize{ 0, 1, 2, 13, 14, 65535, 65536, 65537 };
    const block_choices = [_]BlockSize{ .@"64KB", .@"256KB", .@"1MB", .@"4MB" };
    for (lengths) |len| {
        const source = try gpa.alloc(u8, len);
        defer gpa.free(source);
        for (source, 0..) |*byte, i| byte.* = @truncate(i *% 31 +% i / 97);
        const bound = maxCompressedLength(len);
        const out = try gpa.alloc(u8, bound);
        defer gpa.free(out);
        for (block_choices) |block_size| {
            const levels = [_]Level{ .@"1", .@"2", .@"9" };
            for (levels) |level| {
                const n = try compress(source, out, .{
                    .level = level,
                    .block_size = block_size,
                    .block_checksum = true,
                });
                try testing.expect(n <= bound);
                try expectFrameRoundTrip(out[0..n], source);
            }
        }
    }
}
