//! LZ4 block and frame decoder. Entry points: `decompressBlock`,
//! `decompressBlockBounded`, `decompressBlockWithHistory`, and one-shot frame
//! `decompress`.
//!
//! Sequences are decoded in order because a match can reference bytes just
//! written. Literal and non-overlapping match copies use fastmem. Overlapping
//! matches use the shared SIMD kernel in `src/internal/match.zig`; a match
//! that begins in the linked history copies its history prefix first, then the
//! overlapping rest from the output.
//!
//! The block decoder enforces the sequence grammar and both buffers' bounds.
//! It does not enforce the encoder-side five-literal and 12-byte end margins,
//! so valid blocks from encoders with different tail policies remain readable.
//!
//! Format: docs/specs/lz4-block-format.md, "Compressed block format"; and
//! docs/specs/lz4-frame-format.md (headings cited at the frame tests).

const std = @import("std");
const assert = std.debug.assert;
const math = std.math;
const testing = std.testing;

const fastmem = @import("fastmem");

const internal = @import("../internal/root.zig");
const copyMatch = internal.match.copyMatch;
const internal_sentinel = internal.sentinel;
const common = @import("common.zig");
const readInt = common.readInt;
const frame = @import("frame.zig");

const guard_len = 256;

/// A block or frame is empty, truncated, malformed, over a limit, or does
/// not fit the caller's target. The full vocabulary is in `frame.zig`
/// (note §5.3); `decompressBlock` itself returns only `DecompressionFailed`,
/// `decompressBlockBounded` adds `BufferTooSmall` for its capacity cap, and
/// `decompress` uses the frame errors.
pub const DecompressError = frame.DecompressError;

/// The format's match window: offset 65,536 cannot be encoded, so at most the
/// last 65,536 bytes of history are addressable.
const history_max: usize = 1 << 16;

/// Read a literal or match length after its token nibble. `base` is 0 for a
/// literal and 4 for a match. Every 255 extension byte requires another byte.
/// The overflow check runs in every build mode for hostile input.
inline fn readLength(
    source: []const u8,
    in_pos: *usize,
    nibble: u8,
    base: usize,
) DecompressError!usize {
    var length = base + nibble;
    if (nibble < 15) return length;

    while (true) {
        if (in_pos.* == source.len) return error.DecompressionFailed;
        const byte = source[in_pos.*];
        in_pos.* += 1;
        if (length > math.maxInt(usize) - @as(usize, byte)) {
            return error.DecompressionFailed;
        }
        length += byte;
        if (byte != 255) return length;
    }
}

/// The addressable tail of `history`: the last 64 KiB (only offsets up to
/// 65,535 exist in the format).
inline fn historyTail(history: []const u8) []const u8 {
    if (history.len <= history_max) return history;
    return history[history.len - history_max ..];
}

/// Copy one match into `target` at `out_pos`. `history` is the linked
/// history in front of the current block; only its last 64 KiB can be
/// referenced. The caller validated `offset` and `out_pos + match_len <=
/// target.len`.
fn copyMatchWithHistory(
    target: []u8,
    out_pos: usize,
    offset: usize,
    match_len: usize,
    history: []const u8,
) DecompressError!void {
    assert(out_pos + match_len <= target.len);
    const hist = historyTail(history);
    if (offset == 0 or offset > out_pos + hist.len) return error.DecompressionFailed;

    if (offset <= out_pos) {
        copyMatch(target, out_pos, offset, match_len);
        return;
    }

    // The match starts in the history and may continue into the output.
    // Copy the history prefix, then the rest is the standard overlapping
    // copy at distance `offset` (at that point the write position equals
    // `offset` and the source is target[0..]).
    const into_history = offset - out_pos;
    const first_len = @min(match_len, into_history);
    const hist_start = hist.len - into_history;
    fastmem.copy(
        u8,
        target[out_pos..][0..first_len],
        hist[hist_start..][0..first_len],
    );
    const remaining = match_len - first_len;
    if (remaining > 0) {
        copyMatch(target, out_pos + first_len, offset, remaining);
    }
}

/// Decode one raw LZ4 block from `source` into `target` with `target` as a
/// capacity cap, returning the decoded length. Linked history may be empty;
/// `decompressBlockWithHistory` adds it.
///
/// Returns `error.BufferTooSmall` when the decoded output would exceed
/// `target.len`, and `error.DecompressionFailed` for an empty or truncated
/// source, a length overflow, input or output overrun, offset zero, an offset
/// before the output (and history) start, or a missing final literal
/// sequence. Never writes past `target`; after an error its contents are
/// unspecified. Does not allocate.
pub fn decompressBlockBounded(source: []const u8, target: []u8) DecompressError!usize {
    return decompressBlockWithHistory(source, target, &.{});
}

/// As `decompressBlockBounded`, with the last 64 KiB of `history` in front of
/// the output as match history for linked blocks (offsets up to 65,535). A
/// match may begin in the history and continue into the output.
pub fn decompressBlockWithHistory(
    source: []const u8,
    target: []u8,
    history: []const u8,
) DecompressError!usize {
    if (source.len == 0) return error.DecompressionFailed;
    const hist = historyTail(history);

    var in_pos: usize = 0;
    var out_pos: usize = 0;
    while (true) {
        const token = source[in_pos];
        in_pos += 1;

        const literal_len = try readLength(source, &in_pos, token >> 4, 0);
        if (literal_len > source.len - in_pos) return error.DecompressionFailed;
        if (literal_len > target.len - out_pos) return error.BufferTooSmall;
        fastmem.copy(u8, target[out_pos..][0..literal_len], source[in_pos..][0..literal_len]);
        in_pos += literal_len;
        out_pos += literal_len;

        // End of block conditions §1: the final sequence ends after literals.
        // Its low token bits are unused and deliberately ignored.
        if (in_pos == source.len) return out_pos;

        if (source.len - in_pos < 2) return error.DecompressionFailed;
        const offset = readInt(u16, source[in_pos..][0..2]);
        in_pos += 2;
        if (offset == 0 or offset > out_pos + hist.len) {
            return error.DecompressionFailed;
        }

        const match_len = try readLength(source, &in_pos, token & 15, 4);
        if (match_len > target.len - out_pos) return error.BufferTooSmall;
        try copyMatchWithHistory(target, out_pos, offset, match_len, hist);
        out_pos += match_len;

        // A match is followed by another token. Ending here omits the final
        // literal-only sequence, even when the expected output is complete.
        if (in_pos == source.len) return error.DecompressionFailed;
    }
}

/// Decompress one raw LZ4 block from `source` into `target` and return the
/// bytes written. `target.len` is the expected decoded length, carried out of
/// band by the block's container. Success always returns `target.len`.
///
/// Returns `error.DecompressionFailed` for an empty or truncated source, a
/// length overflow, input or output overrun, offset zero, an offset before the
/// output's start, a missing final literal sequence, or decoded output shorter
/// than `target.len`. `source` and `target` must not overlap. Never writes
/// past `target`; after an error its contents are unspecified. Does not
/// allocate.
pub fn decompressBlock(source: []const u8, target: []u8) DecompressError!usize {
    const written = decompressBlockBounded(source, target) catch |err| switch (err) {
        error.BufferTooSmall => return error.DecompressionFailed,
        else => |e| return e,
    };
    if (written != target.len) return error.DecompressionFailed;
    return written;
}

/// Decode one LZ4 standard frame from `source` into `target` and return the
/// decoded length. `target` is a capacity: `BufferTooSmall` means the decoded
/// frame does not fit.
///
/// Leading skippable frames are skipped; a flow of skippable frames with no
/// standard frame decodes zero bytes. Trailing bytes after the standard
/// frame's footer are ignored. Linked blocks reference the already-written
/// target prefix, which doubles as their history. Every checksum and a
/// present content size are verified; a DictID flag is `DictionaryRequired`,
/// and the legacy magic is `LegacyFrameUnsupported`. Empty input is
/// `Truncated`. Never writes past `target`; after an error its contents are
/// unspecified. Does not allocate.
pub fn decompress(source: []const u8, target: []u8) DecompressError!usize {
    const frame_source = (try skipLeadingSkippable(source)) orelse return 0;
    const header = try frame.parseHeader(frame_source);
    const header_len = frame.headerLenFromFlg(frame_source[4]);
    var body_at = header_len;
    var out_pos: usize = 0;

    while (true) {
        if (frame_source.len - body_at < 4) return error.Truncated;
        const raw_header = readInt(u32, frame_source[body_at..][0..4]);
        body_at += 4;
        const block_header = frame.parseBlockHeader(raw_header);
        switch (block_header.kind) {
            .end_mark => return finishFrame(frame_source, body_at, target[0..out_pos], header),
            .uncompressed, .compressed => {
                const size: usize = @intCast(block_header.size);
                if (size > header.block_max_size) return error.BlockTooLarge;
                if (frame_source.len - body_at < size) return error.Truncated;
                const block_data = frame_source[body_at..][0..size];
                body_at += size;

                if (header.block_checksum) {
                    if (frame_source.len - body_at < 4) return error.Truncated;
                    const want = readInt(u32, frame_source[body_at..][0..4]);
                    body_at += 4;
                    if (frame.blockChecksum(block_data) != want) {
                        return error.WrongBlockChecksum;
                    }
                }
                out_pos = try decodeFrameBlock(
                    block_header.kind,
                    block_data,
                    target,
                    out_pos,
                    header,
                );
            },
        }
    }
}

/// Decode one non-EndMark frame block into `target`, returning the new total
/// output length.
fn decodeFrameBlock(
    kind: frame.BlockKind,
    block_data: []const u8,
    target: []u8,
    out_pos: usize,
    header: frame.Header,
) DecompressError!usize {
    if (kind == .uncompressed) {
        if (block_data.len > target.len - out_pos) return error.BufferTooSmall;
        fastmem.copy(u8, target[out_pos..][0..block_data.len], block_data);
        return out_pos + block_data.len;
    }

    const remaining = target.len - out_pos;
    const cap = @min(remaining, header.block_max_size);
    const dest = target[out_pos..][0..cap];
    const history = if (header.block_independent) &[_]u8{} else target[0..out_pos];
    const written = decompressBlockWithHistory(block_data, dest, history) catch |err| switch (err) {
        error.BufferTooSmall => {
            if (header.block_max_size <= remaining) return error.BlockTooLarge;
            return error.BufferTooSmall;
        },
        else => |e| return e,
    };
    return out_pos + written;
}

/// Verify a frame footer (optional content checksum and content size) after
/// the EndMark and return `decoded.len`. `body_at` points just past the
/// EndMark word.
fn finishFrame(
    source: []const u8,
    body_at: usize,
    decoded: []const u8,
    header: frame.Header,
) DecompressError!usize {
    var at = body_at;
    if (header.content_checksum) {
        if (source.len - at < 4) return error.Truncated;
        const want = readInt(u32, source[at..][0..4]);
        at += 4;
        if (frame.contentChecksum(decoded) != want) return error.WrongChecksum;
    }
    if (header.content_size) |want_size| {
        if (@as(u64, @intCast(decoded.len)) != want_size) {
            return error.WrongContentSize;
        }
    }
    return decoded.len;
}

/// Skip leading skippable frames (magic `0x184D2A50`..`0x184D2A5F`). Returns
/// the remaining source starting at the standard frame's magic, or null when
/// only skippable frames preceded the end of input. Empty input with no
/// skippable frame is `Truncated`; a truncated skippable header or payload is
/// `Truncated`; the legacy magic is `LegacyFrameUnsupported`; any other
/// magic is `BadMagic`.
fn skipLeadingSkippable(source: []const u8) DecompressError!?[]const u8 {
    var rest = source;
    var saw_skippable = false;
    while (true) {
        if (rest.len == 0) {
            if (saw_skippable) return null;
            return error.Truncated;
        }
        if (rest.len < 4) return error.Truncated;
        const raw_magic = readInt(u32, rest[0..4]);
        switch (frame.classifyMagic(raw_magic)) {
            .standard => return rest,
            .legacy => return error.LegacyFrameUnsupported,
            .unknown => return error.BadMagic,
            .skippable => {
                if (rest.len < 8) return error.Truncated;
                const size = readInt(u32, rest[4..8]);
                const total: u64 = 8 + @as(u64, size);
                if (@as(u64, rest.len) < total) return error.Truncated;
                const skip: usize = @intCast(total);
                rest = rest[skip..];
                saw_skippable = true;
            },
        }
    }
}

test "decompress: the empty block is one zero token" {
    // docs/specs/lz4-block-format.md, End of block conditions §2.
    const source = [_]u8{0};
    const written = try decompressBlock(&source, &.{});
    try testing.expectEqual(@as(usize, 0), written);
}

test "decompress: a literal-only block" {
    // docs/specs/lz4-block-format.md, Compressed block format: literal nibble.
    const source = [_]u8{ 0x30, 'a', 'b', 'c' };
    var target: [3]u8 = undefined;
    const written = try decompressBlock(&source, &target);
    try testing.expectEqual(@as(usize, 3), written);
    try testing.expectEqualSlices(u8, "abc", &target);
}

test "decompress: an overlapping offset-one match" {
    // docs/specs/lz4-block-format.md, Safe decoding: overlap match.
    // One literal 'A', a four-byte match at offset 1, then the final token.
    const source = [_]u8{ 0x10, 'A', 1, 0, 0 };
    var target: [5]u8 = undefined;
    const written = try decompressBlock(&source, &target);
    try testing.expectEqual(@as(usize, 5), written);
    try testing.expectEqualSlices(u8, "AAAAA", &target);
}

test "decompress: an empty compressed slice is invalid" {
    try testing.expectError(error.DecompressionFailed, decompressBlock(&.{}, &.{}));
}

test "decompress bounded: capacity semantics and sentinel tail" {
    // docs/specs/lz4-block-format.md, "Compressed block format" and "Safe
    // decoding": a bounded target returns the decoded length and leaves the
    // bytes past it untouched; a cap too small is BufferTooSmall.
    const literal_block = "\x30abc";
    var buffer: [5 + guard_len]u8 = undefined;
    internal_sentinel.fill(&buffer);
    const written = try decompressBlockBounded(literal_block, buffer[0..5]);
    try testing.expectEqual(@as(usize, 3), written);
    try testing.expectEqualSlices(u8, "abc", buffer[0..written]);
    try internal_sentinel.expect(&buffer, written);

    internal_sentinel.fill(&buffer);
    try testing.expectError(
        error.BufferTooSmall,
        decompressBlockBounded(literal_block, buffer[0..2]),
    );
    for (buffer[2..], 2..) |byte, i| {
        try testing.expectEqual(internal_sentinel.at(i), byte);
    }

    // The exact-length entry point still refuses a short decode.
    try testing.expectError(error.DecompressionFailed, decompressBlock("\x00", buffer[0..1]));
}

test "decompress history: matches reach into history and across the boundary" {
    // docs/specs/lz4-block-format.md, "Safe decoding": a match copies from
    // the history before the block; offsets may reach into it and continue
    // into the output.
    var buffer: [8 + guard_len]u8 = undefined;
    internal_sentinel.fill(&buffer);
    // Two literals "ZZ", then offset 6 (4 history bytes + the 2 literals),
    // four-byte match, empty final literal sequence.
    const source = "\x20ZZ\x06\x00\x00";
    const written = try decompressBlockWithHistory(source, buffer[0..8], "ABCD");
    try testing.expectEqual(@as(usize, 6), written);
    try testing.expectEqualSlices(u8, "ZZABCD", buffer[0..6]);
    try internal_sentinel.expect(&buffer, written);

    internal_sentinel.fill(&buffer);
    const crossing = "\x12C\x03\x00\x00";
    const crossed = try decompressBlockWithHistory(crossing, buffer[0..8], "AB");
    try testing.expectEqual(@as(usize, 7), crossed);
    try testing.expectEqualSlices(u8, "CABCABC", buffer[0..7]);
    try internal_sentinel.expect(&buffer, crossed);

    // An offset past the available history is rejected.
    try testing.expectError(
        error.DecompressionFailed,
        decompressBlockWithHistory("\x00\x05\x00\x00", buffer[0..8], "ABCD"),
    );
}

test "decompress history: the last 64 KiB of history is addressable" {
    // docs/specs/lz4-block-format.md, "Compressed block format: offset": the
    // maximum offset is 65,535, reaching into the tail of a longer history.
    const gpa = testing.allocator;
    const history_len = history_max + 4;
    const history = try gpa.alloc(u8, history_len);
    defer gpa.free(history);
    fastmem.set(u8, history, 'A');
    fastmem.copy(u8, history[history_len - history_max + 1 ..][0..4], "WXYZ");
    var buffer: [4 + guard_len]u8 = undefined;
    internal_sentinel.fill(&buffer);
    const source = "\x00\xff\xff\x00";
    const written = try decompressBlockWithHistory(source, buffer[0..4], history);
    try testing.expectEqual(@as(usize, 4), written);
    try testing.expectEqualSlices(u8, "WXYZ", buffer[0..4]);
    try internal_sentinel.expect(&buffer, written);
}
