//! Hand-composed LZ4 block fixtures from docs/specs/lz4-block-format.md.
//! The table covers both token fields, the final-sequence grammar, overlap,
//! and corrupt-input refusals. The sweep checks every small offset against an
//! independently constructed expected output and a decode-overrun sentinel.

const std = @import("std");
const print = std.debug.print;
const testing = std.testing;

const fastmem = @import("fastmem");
const fixtures = @import("fixtures");

const internal = @import("../internal/root.zig");
const sentinel = internal.sentinel;
const repeat = @import("../repeat.zig");
const common = @import("common.zig");
const readInt = common.readInt;
const decode = @import("decode.zig");
const decompressBlock = decode.decompressBlock;
const frame = @import("frame.zig");

const guard_len = 256;

/// Read one length in the encoder-output walker. This is deliberately separate
/// from the decoder's helper: the walker checks the encoder's tail policy.
fn readEncodedLength(block: []const u8, in_pos: *usize, nibble: u8, base: usize) !usize {
    var length = base + nibble;
    if (nibble < 15) return length;
    while (true) {
        if (in_pos.* == block.len) return error.InvalidEncodedBlock;
        const byte = block[in_pos.*];
        in_pos.* += 1;
        length += byte;
        if (byte != 255) return length;
    }
}

/// Check the encoder-side end conditions independently of both decoders. The
/// walker records each match's output position and the final literal run.
pub fn expectEncoderBlock(source: []const u8, block: []const u8) !void {
    var in_pos: usize = 0;
    var out_pos: usize = 0;
    var sequences: usize = 0;
    var last_match_start: ?usize = null;

    while (true) {
        if (in_pos == block.len) return error.InvalidEncodedBlock;
        const token = block[in_pos];
        in_pos += 1;
        sequences += 1;

        const literal_len = try readEncodedLength(block, &in_pos, token >> 4, 0);
        if (literal_len > block.len - in_pos) return error.InvalidEncodedBlock;
        in_pos += literal_len;
        out_pos += literal_len;

        if (in_pos == block.len) {
            try testing.expectEqual(source.len, out_pos);
            if (source.len >= 5) try testing.expect(literal_len >= 5);
            if (last_match_start) |start| try testing.expect(start + 12 <= source.len);
            if (source.len < 14) {
                try testing.expectEqual(@as(usize, 1), sequences);
                try testing.expect(last_match_start == null);
            }
            return;
        }

        if (block.len - in_pos < 2) return error.InvalidEncodedBlock;
        const offset = readInt(u16, block[in_pos..][0..2]);
        in_pos += 2;
        if (offset == 0 or offset > out_pos) return error.InvalidEncodedBlock;
        const match_len = try readEncodedLength(block, &in_pos, token & 15, 4);
        last_match_start = out_pos;
        out_pos += match_len;
        if (out_pos > source.len) return error.InvalidEncodedBlock;
    }
}

/// Whether any match in `block` reads from an earlier 64 KiB segment. The
/// decoder does not care, but the encoder's candidate reconstruction does, and
/// nothing else in the tests observes it.
pub fn crossesSegment(block: []const u8) !bool {
    const window_size = 1 << 16;
    var in_pos: usize = 0;
    var out_pos: usize = 0;
    while (true) {
        if (in_pos == block.len) return error.InvalidEncodedBlock;
        const token = block[in_pos];
        in_pos += 1;
        const literal_len = try readEncodedLength(block, &in_pos, token >> 4, 0);
        if (literal_len > block.len - in_pos) return error.InvalidEncodedBlock;
        in_pos += literal_len;
        out_pos += literal_len;
        if (in_pos == block.len) return false;
        if (block.len - in_pos < 2) return error.InvalidEncodedBlock;
        const offset = readInt(u16, block[in_pos..][0..2]);
        in_pos += 2;
        if (offset == 0 or offset > out_pos) return error.InvalidEncodedBlock;
        const segment_start = (out_pos / window_size) * window_size;
        if (out_pos - offset < segment_start) return true;
        const match_len = try readEncodedLength(block, &in_pos, token & 15, 4);
        out_pos += match_len;
    }
}

const DecodeCase = struct {
    desc: []const u8,
    source: []const u8,
    decoded_len: usize,
    want: []const u8,
    want_err: bool,
};

fn checkDecodeCase(buffer: []u8, case: DecodeCase) !void {
    testing.expect(case.decoded_len + guard_len <= buffer.len) catch {
        return error.TestUnexpectedSize;
    };
    sentinel.fill(buffer[0 .. case.decoded_len + guard_len]);
    const target = buffer[0..case.decoded_len];
    if (case.want_err) {
        try testing.expectError(error.DecompressionFailed, decompressBlock(case.source, target));
    } else {
        const written = try decompressBlock(case.source, target);
        try testing.expectEqual(case.decoded_len, written);
        try testing.expectEqualSlices(u8, case.want, target);
    }
    try sentinel.expect(buffer[0 .. case.decoded_len + guard_len], case.decoded_len);
}

const valid_cases = valid: {
    @setEvalBranchQuota(10_000);
    break :valid [_]DecodeCase{
        .{
            .desc = "empty input is one zero token",
            .source = "\x00",
            .decoded_len = 0,
            .want = "",
            .want_err = false,
        },
        .{
            .desc = "the final token ignores its match bits",
            .source = "\x0f",
            .decoded_len = 0,
            .want = "",
            .want_err = false,
        },
        .{
            .desc = "the final literal token ignores its match bits",
            .source = "\x3fabc",
            .decoded_len = 3,
            .want = "abc",
            .want_err = false,
        },
        .{
            .desc = "literal length 15 has a zero extension",
            .source = "\xf0\x00123456789abcdef",
            .decoded_len = 15,
            .want = "123456789abcdef",
            .want_err = false,
        },
        .{
            .desc = "literal length 48 from the specification",
            .source = "\xf0\x21" ++ repeat.repeatString(".", 48),
            .decoded_len = 48,
            .want = repeat.repeatString(".", 48),
            .want_err = false,
        },
        .{
            .desc = "literal length 280 from the specification",
            .source = "\xf0\xff\x0a" ++ repeat.repeatString(".", 280),
            .decoded_len = 280,
            .want = repeat.repeatString(".", 280),
            .want_err = false,
        },
        .{
            .desc = "a four-byte match and an empty final sequence",
            .source = "\x40abcd\x04\x00\x00",
            .decoded_len = 8,
            .want = "abcdabcd",
            .want_err = false,
        },
        .{
            .desc = "one trailing literal and a late last match are accepted",
            .source = "\x40abcd\x04\x00\x10z",
            .decoded_len = 9,
            .want = "abcdabcdz",
            .want_err = false,
        },
        .{
            .desc = "match length 19 has a zero extension",
            .source = "\x1fA\x01\x00\x00\x00",
            .decoded_len = 20,
            .want = repeat.repeatString("A", 20),
            .want_err = false,
        },
        .{
            .desc = "a match length crosses the 255 extension",
            .source = "\x1fA\x01\x00\xff\x00\x00",
            .decoded_len = 275,
            .want = repeat.repeatString("A", 275),
            .want_err = false,
        },
        .{
            .desc = "a zero-literal match follows another match",
            .source = "\x40abcd\x04\x00\x00\x04\x00\x00",
            .decoded_len = 12,
            .want = "abcdabcdabcd",
            .want_err = false,
        },
    };
};

fn invalid(desc: []const u8, source: []const u8, decoded_len: usize) DecodeCase {
    return .{
        .desc = desc,
        .source = source,
        .decoded_len = decoded_len,
        .want = "",
        .want_err = true,
    };
}

const invalid_cases = [_]DecodeCase{
    invalid("empty source", "", 0),
    invalid("missing literal extension", "\xf0", 0),
    invalid("truncated literal extension", "\xf0\xff", 0),
    invalid("truncated literals", "\x30ab", 3),
    invalid("literals overflow the expected output", "\x30abc", 2),
    invalid("missing offset", "\x10A", 5),
    invalid("truncated offset", "\x10A\x01", 5),
    invalid("zero offset", "\x10A\x00\x00\x00", 5),
    invalid("offset before output start", "\x10A\x02\x00\x00", 5),
    invalid("offset before an empty output", "\x00\x01\x00\x00", 4),
    invalid("missing match extension", "\x1fA\x01\x00", 20),
    invalid("truncated match extension", "\x1fA\x01\x00\xff", 275),
    invalid("missing final literal sequence", "\x10A\x01\x00", 5),
    invalid("match overflows the expected output", "\x11A\x01\x00\x00", 5),
    invalid("final sequence falls short", "\x10A\x01\x00\x00", 6),
    invalid("trailing token after final literals", "\x30abc\x00", 3),
};

test "golden decode: valid block vectors" {
    // docs/specs/lz4-block-format.md, Compressed block format and End of block
    // conditions §1. The late-match case deliberately breaks §2 and §3.
    var buffer: [512 + guard_len]u8 = undefined;
    for (valid_cases) |case| {
        checkDecodeCase(&buffer, case) catch |err| {
            print("\nFAIL: {s}\n", .{case.desc});
            return err;
        };
    }
}

test "golden decode: corrupt and inconsistent blocks fail" {
    // docs/specs/lz4-block-format.md, Safe decoding and Large lengths.
    var buffer: [512 + guard_len]u8 = undefined;
    for (invalid_cases) |case| {
        checkDecodeCase(&buffer, case) catch |err| {
            print("\nFAIL: {s}\n", .{case.desc});
            return err;
        };
    }
}

/// Append a token extension for a length whose nibble is 15.
fn putExtendedLength(target: []u8, length: usize) usize {
    var remaining = length - 15;
    var written: usize = 0;
    while (remaining >= 255) : (remaining -= 255) {
        target[written] = 255;
        written += 1;
    }
    target[written] = @intCast(remaining);
    return written + 1;
}

test "golden decode: length, offset, and suffix sweep" {
    // docs/specs/lz4-block-format.md, Compressed block format: offset and
    // matchlength. The expected match is built one byte at a time, independent
    // of the decoder's SIMD copy machinery.
    const prefix = "abcdefghijklmnopqrstuvwxyz012345";
    const suffix = "ABCDEFGH";
    var source_buf: [256]u8 = undefined;
    var want_buf: [128]u8 = undefined;
    var got_buf: [128 + guard_len]u8 = undefined;

    for (4..41) |match_len| {
        for (1..33) |offset| {
            for (0..9) |suffix_len| {
                const decoded_len = prefix.len + match_len + suffix_len;
                const match_code = match_len - 4;
                var in_pos: usize = 0;
                source_buf[in_pos] = 0xf0 | @as(u8, @intCast(@min(match_code, 15)));
                in_pos += 1;
                in_pos += putExtendedLength(source_buf[in_pos..], prefix.len);
                internal.constant.copyInto(prefix, source_buf[in_pos..][0..prefix.len]);
                in_pos += prefix.len;
                source_buf[in_pos] = @truncate(offset);
                source_buf[in_pos + 1] = 0;
                in_pos += 2;
                if (match_code >= 15) {
                    in_pos += putExtendedLength(source_buf[in_pos..], match_code);
                }
                source_buf[in_pos] = @intCast(suffix_len << 4);
                in_pos += 1;
                fastmem.copy(u8, source_buf[in_pos..][0..suffix_len], suffix[0..suffix_len]);
                in_pos += suffix_len;

                internal.constant.copyInto(prefix, want_buf[0..prefix.len]);
                for (0..match_len) |i| {
                    want_buf[prefix.len + i] = want_buf[prefix.len + i - offset];
                }
                fastmem.copy(
                    u8,
                    want_buf[prefix.len + match_len ..][0..suffix_len],
                    suffix[0..suffix_len],
                );

                const case: DecodeCase = .{
                    .desc = "sweep",
                    .source = source_buf[0..in_pos],
                    .decoded_len = decoded_len,
                    .want = want_buf[0..decoded_len],
                    .want_err = false,
                };
                checkDecodeCase(&got_buf, case) catch |err| {
                    print("\nFAIL length={d} offset={d} suffix={d}: {s}\n", .{
                        match_len, offset, suffix_len, @errorName(err),
                    });
                    return err;
                };
            }
        }
    }
}

test "golden decode: offset 65535" {
    // docs/specs/lz4-block-format.md, Compressed block format: the maximum
    // offset is 65535. A 65,535-byte literal is followed by a four-byte match
    // back to its first four bytes and the final empty token.
    const literal_len = 65535;
    const extension_len = 257;
    const source_len = 1 + extension_len + literal_len + 2 + 1;
    const decoded_len = literal_len + 4;
    const source = try testing.allocator.alloc(u8, source_len);
    defer testing.allocator.free(source);
    var in_pos: usize = 0;
    source[in_pos] = 0xf0;
    in_pos += 1;
    fastmem.set(u8, source[in_pos..][0 .. extension_len - 1], 255);
    in_pos += extension_len - 1;
    source[in_pos] = 240;
    in_pos += 1;
    fastmem.set(u8, source[in_pos..][0..literal_len], '.');
    internal.constant.copyInto("abcd", source[in_pos..][0..4]);
    in_pos += literal_len;
    source[in_pos] = 255;
    source[in_pos + 1] = 255;
    in_pos += 2;
    source[in_pos] = 0;
    in_pos += 1;
    try testing.expectEqual(source_len, in_pos);

    const buffer = try testing.allocator.alloc(u8, decoded_len + guard_len);
    defer testing.allocator.free(buffer);
    sentinel.fill(buffer);
    const written = try decompressBlock(source, buffer[0..decoded_len]);
    try testing.expectEqual(decoded_len, written);
    try testing.expectEqualSlices(u8, "abcd", buffer[0..4]);
    try testing.expectEqualSlices(u8, "abcd", buffer[literal_len..decoded_len]);
    try sentinel.expect(buffer, decoded_len);
}

// ---------------------------------------------------------------------------
// Frame fixtures and tests. Spec: docs/specs/lz4-frame-format.md. The frame
// document has no numbered sections; citations name its headings. Every
// successful decode is sentinel-checked past the decoded length, and every
// refusal checks the guard past the caller's target slice.
// ---------------------------------------------------------------------------
const decodeFrame = decode.decompress;

const FrameCase = struct {
    desc: []const u8,
    source: []const u8,
    want: []const u8,
};

const linked_block1 = "ABCD" ++ repeat.repeatString("0123456789", 6);
const linked_source = "\x04\x22\x4d\x18\x40\x40\xc0" ++
    "\x40\x00\x00\x80" ++ linked_block1 ++
    "\x0b\x00\x00\x00" ++ "\x20ZZ\x42\x00\x50abcde" ++
    "\x00\x00\x00\x00";
const linked_want = linked_block1 ++ "ZZABCDabcde";

const independent_linked_source = "\x04\x22\x4d\x18\x60\x40\x82" ++
    "\x40\x00\x00\x80" ++ linked_block1 ++
    "\x0b\x00\x00\x00" ++ "\x20ZZ\x42\x00\x50abcde" ++
    "\x00\x00\x00\x00";

const frame_valid_cases = [_]FrameCase{
    .{
        .desc = "empty frame, no checksums",
        .source = "\x04\x22\x4d\x18\x60\x40\x82\x00\x00\x00\x00",
        .want = "",
    },
    .{
        .desc = "literal compressed block",
        .source = "\x04\x22\x4d\x18\x60\x40\x82\x0c\x00\x00\x00" ++
            "\xb0hello world\x00\x00\x00\x00",
        .want = "hello world",
    },
    .{
        .desc = "uncompressed block",
        .source = "\x04\x22\x4d\x18\x60\x40\x82\x0b\x00\x00\x80" ++
            "hello world\x00\x00\x00\x00",
        .want = "hello world",
    },
    .{
        .desc = "content size 11",
        .source = "\x04\x22\x4d\x18\x68\x40\x0b\x00\x00\x00\x00\x00\x00\x00\x58" ++
            "\x0b\x00\x00\x80hello world\x00\x00\x00\x00",
        .want = "hello world",
    },
    .{
        .desc = "content checksum",
        .source = "\x04\x22\x4d\x18\x64\x40\xa7\x0b\x00\x00\x80" ++
            "hello world\x00\x00\x00\x00\x22\x66\xbb\xce",
        .want = "hello world",
    },
    .{
        .desc = "block checksum and EndMark",
        .source = "\x04\x22\x4d\x18\x70\x40\xad\x0b\x00\x00\x80" ++
            "hello world\x22\x66\xbb\xce\x00\x00\x00\x00",
        .want = "hello world",
    },
    .{
        .desc = "empty frame with content checksum",
        .source = "\x04\x22\x4d\x18\x64\x40\xa7\x00\x00\x00\x00\x05\x5d\xcc\x02",
        .want = "",
    },
    .{
        .desc = "skippable size 0 before an empty frame",
        .source = "\x50\x2a\x4d\x18\x00\x00\x00\x00" ++
            "\x04\x22\x4d\x18\x60\x40\x82\x00\x00\x00\x00",
        .want = "",
    },
    .{
        .desc = "linked cross-block fixture",
        .source = linked_source,
        .want = linked_want,
    },
    .{
        .desc = "valid empty uncompressed block without block checksum",
        .source = "\x04\x22\x4d\x18\x60\x40\x82\x00\x00\x00\x80\x00\x00\x00\x00",
        .want = "",
    },
    .{
        .desc = "valid empty uncompressed block with block checksum",
        .source = "\x04\x22\x4d\x18\x70\x40\xad\x00\x00\x00\x80\x05\x5d\xcc\x02" ++
            "\x00\x00\x00\x00",
        .want = "",
    },
};

fn frameDecodeOk(source: []const u8, want: []const u8) !void {
    const gpa = testing.allocator;
    const buffer = try gpa.alloc(u8, want.len + guard_len);
    defer gpa.free(buffer);
    sentinel.fill(buffer);
    const n = try decodeFrame(source, buffer[0..want.len]);
    try testing.expectEqual(want.len, n);
    try testing.expectEqualSlices(u8, want, buffer[0..n]);
    try sentinel.expect(buffer, n);
}

fn frameDecodeErr(source: []const u8, target_len: usize, want: anyerror) !void {
    const gpa = testing.allocator;
    const buffer = try gpa.alloc(u8, target_len + guard_len);
    defer gpa.free(buffer);
    sentinel.fill(buffer);
    try testing.expectError(want, decodeFrame(source, buffer[0..target_len]));
    for (buffer[target_len..], target_len..) |byte, i| {
        try testing.expectEqual(sentinel.at(i), byte);
    }
}

test "golden frame decode: hand-composed valid frames" {
    // docs/specs/lz4-frame-format.md, "General Structure of LZ4 Frame format",
    // "Frame Descriptor", "Data Blocks", and "Skippable Frames". Every decode
    // keeps the sentinel past the decoded length.
    for (frame_valid_cases) |case| {
        frameDecodeOk(case.source, case.want) catch |err| {
            print("\nFAIL frame: {s}\n", .{case.desc});
            return err;
        };
    }
}

test "golden frame decode: independent blocks refuse linked cross-block offset" {
    // docs/specs/lz4-frame-format.md, "Frame Descriptor — Block Independence
    // flag": with B.Indep=1 a block must not reference previous blocks.
    try frameDecodeErr(independent_linked_source, linked_want.len, error.DecompressionFailed);
}

test "golden frame decode: target capacity and trailing bytes" {
    // docs/specs/lz4-frame-format.md, "General Structure — Content Checksum":
    // trailing bytes are not part of the frame; the one-shot decoder ignores
    // them. A target that is too small is BufferTooSmall, and a larger target
    // keeps its tail untouched.
    const gpa = testing.allocator;
    const padded = "\x04\x22\x4d\x18\x60\x40\x82\x0b\x00\x00\x80" ++
        "hello world\x00\x00\x00\x00" ++ "\xff\x00garbage";
    const buffer = try gpa.alloc(u8, 64 + guard_len);
    defer gpa.free(buffer);
    sentinel.fill(buffer);
    const n = try decodeFrame(padded, buffer[0..32]);
    try testing.expectEqual(@as(usize, 11), n);
    try testing.expectEqualStrings("hello world", buffer[0..n]);
    try sentinel.expect(buffer, n);
    try frameDecodeErr(padded, 10, error.BufferTooSmall);
}

test "golden frame decode: truncation fails at every prefix" {
    // docs/specs/lz4-frame-format.md, "Frame Descriptor", "Data Blocks — Data",
    // "EndMark", "General Structure — Content Checksum": input cut inside any
    // field is Truncated. A one-shot decode of empty input is Truncated too.
    const cases = [_][]const u8{
        "\x04\x22\x4d\x18\x60\x40\x82\x00\x00\x00\x00",
        "\x04\x22\x4d\x18\x64\x40\xa7\x0b\x00\x00\x80" ++
            "hello world\x00\x00\x00\x00\x22\x66\xbb\xce",
    };
    for (cases) |source| {
        for (0..source.len) |prefix| {
            try frameDecodeErr(source[0..prefix], 11, error.Truncated);
        }
        try frameDecodeOk(source, if (source.len > 20) "hello world" else "");
    }
}

test "golden frame decode: content size mismatch and zero content size" {
    // docs/specs/lz4-frame-format.md, "Frame Descriptor — Content Size": the
    // value validates content correctness in both directions; zero is valid.
    // A frame with content size 0 and an empty payload decodes to zero bytes.
    var header_bytes: [frame.max_header_len]u8 = undefined;
    const header: frame.Header = .{
        .block_independent = true,
        .block_checksum = false,
        .content_size = 0,
        .content_checksum = false,
        .dict_id = null,
        .block_size_id = 4,
        .block_max_size = 64 * 1024,
    };
    const header_len = frame.writeHeader(&header_bytes, header);
    var empty_frame: [frame.max_header_len + 4]u8 = undefined;
    fastmem.copy(u8, empty_frame[0..header_len], header_bytes[0..header_len]);
    frame.writeEndMark(empty_frame[header_len..]);
    try frameDecodeOk(empty_frame[0 .. header_len + 4], "");

    const nonempty_with_zero = "\x04\x22\x4d\x18\x68\x40\x00\x00\x00\x00\x00\x00\x00\x00\x05" ++
        "\x0b\x00\x00\x80hello world\x00\x00\x00\x00";
    try frameDecodeErr(nonempty_with_zero, 11, error.WrongContentSize);

    var wrong_header: [frame.max_header_len]u8 = undefined;
    const wrong: frame.Header = .{
        .block_independent = true,
        .block_checksum = false,
        .content_size = 10,
        .content_checksum = false,
        .dict_id = null,
        .block_size_id = 4,
        .block_max_size = 64 * 1024,
    };
    const wrong_len = frame.writeHeader(&wrong_header, wrong);
    var frame_bytes: [40]u8 = undefined;
    fastmem.copy(u8, frame_bytes[0..wrong_len], wrong_header[0..wrong_len]);
    frame.writeBlockHeader(frame_bytes[wrong_len..], .uncompressed, 11);
    internal.constant.copyInto("hello world", frame_bytes[wrong_len + 4 ..][0..11]);
    frame.writeEndMark(frame_bytes[wrong_len + 15 ..]);
    try frameDecodeErr(frame_bytes[0 .. wrong_len + 19], 11, error.WrongContentSize);
}

test "golden frame decode: header, version, reserved, and checksum refusals" {
    // docs/specs/lz4-frame-format.md, "Frame Descriptor — Version Number",
    // "Reserved bits", "Block Maximum Size", "Header Checksum", and
    // "Legacy frame — Magic Number".
    try frameDecodeErr("", 0, error.Truncated);
    try frameDecodeErr("\x00\x22\x4d\x18\x60\x40\x82\x00\x00\x00\x00", 0, error.BadMagic);
    try frameDecodeErr("\x02\x21\x4c\x18", 0, error.LegacyFrameUnsupported);
    try frameDecodeErr("\x02\x21\x4c\x18\x00\x00\x00\x00", 0, error.LegacyFrameUnsupported);

    const empty_frame = "\x04\x22\x4d\x18\x60\x40\x82\x00\x00\x00\x00";
    var bad: [empty_frame.len]u8 = undefined;
    internal.constant.copyInto(empty_frame, &bad);

    bad[4] = 0x20; // version 00
    try frameDecodeErr(&bad, 0, error.BadVersion);
    bad[4] = 0xA0; // version 10
    try frameDecodeErr(&bad, 0, error.BadVersion);
    bad[4] = 0xE0; // version 11
    try frameDecodeErr(&bad, 0, error.BadVersion);
    internal.constant.copyInto(empty_frame, &bad);

    bad[4] |= frame.flg_reserved;
    try frameDecodeErr(&bad, 0, error.ReservedBitsSet);
    internal.constant.copyInto(empty_frame, &bad);
    bad[5] |= frame.bd_reserved_high;
    try frameDecodeErr(&bad, 0, error.ReservedBitsSet);
    internal.constant.copyInto(empty_frame, &bad);
    bad[5] |= frame.bd_reserved_low;
    try frameDecodeErr(&bad, 0, error.ReservedBitsSet);

    inline for (.{ 0, 1, 2, 3 }) |id| {
        internal.constant.copyInto(empty_frame, &bad);
        bad[5] = @as(u8, id) << 4;
        bad[6] = frame.headerChecksum(bad[4..6]);
        try frameDecodeErr(&bad, 0, error.BadBlockSize);
    }

    internal.constant.copyInto(empty_frame, &bad);
    bad[6] ^= 0x01;
    try frameDecodeErr(&bad, 0, error.BadHeaderChecksum);

    // DictID flag set with a valid header checksum: refused by D5.
    var dict_full: [15]u8 = undefined;
    internal.constant.copyInto("\x04\x22\x4d\x18\x61\x40", dict_full[0..6]);
    internal.constant.copyInto("\xef\xbe\xad\xde", dict_full[6..10]);
    dict_full[10] = frame.headerChecksum(dict_full[4..10]);
    frame.writeEndMark(dict_full[11..]);
    try frameDecodeErr(&dict_full, 0, error.DictionaryRequired);
}

test "golden frame decode: checksum refusals" {
    // docs/specs/lz4-frame-format.md, "Data Blocks — Block checksum" (over the
    // raw stored bytes) and "General Structure — Content Checksum".
    const content_ok = "\x04\x22\x4d\x18\x64\x40\xa7\x0b\x00\x00\x80" ++
        "hello world\x00\x00\x00\x00\x22\x66\xbb\xce";
    var bad_content: [content_ok.len]u8 = undefined;
    internal.constant.copyInto(content_ok, &bad_content);
    bad_content[bad_content.len - 1] ^= 0x01;
    try frameDecodeErr(&bad_content, 11, error.WrongChecksum);

    const block_ok = "\x04\x22\x4d\x18\x70\x40\xad\x0b\x00\x00\x80" ++
        "hello world\x22\x66\xbb\xce\x00\x00\x00\x00";
    var bad_block: [block_ok.len]u8 = undefined;
    internal.constant.copyInto(block_ok, &bad_block);
    bad_block[22] ^= 0x01;
    try frameDecodeErr(&bad_block, 11, error.WrongBlockChecksum);

    // A compressed block whose block checksum was taken over the decoded
    // bytes rather than the raw compressed bytes must be rejected.
    const wrong_scope = "\x04\x22\x4d\x18\x70\x40\xad\x0c\x00\x00\x00" ++
        "\xb0hello world\x22\x66\xbb\xce\x00\x00\x00\x00";
    try frameDecodeErr(wrong_scope, 11, error.WrongBlockChecksum);

    // Missing block checksum after an empty uncompressed block is Truncated.
    const missing_block_crc = "\x04\x22\x4d\x18\x70\x40\xad\x00\x00\x00\x80";
    try frameDecodeErr(missing_block_crc, 0, error.Truncated);
}

test "golden frame decode: block size limits and malformed payloads" {
    // docs/specs/lz4-frame-format.md, "Data Blocks — Block Size": the block
    // size shall never exceed Block_Maximum_Size; "Data Blocks — Data": a
    // malformed payload follows the block format and fails DecompressionFailed.
    try frameDecodeErr("\x04\x22\x4d\x18\x60\x40\x82\x01\x00\x01\x00", 0, error.BlockTooLarge);
    try frameDecodeErr("\x04\x22\x4d\x18\x60\x40\x82\x01\x00\x01\x80", 0, error.BlockTooLarge);

    // malformed raw block inside a well-formed frame: token 0x10 | 'A' |
    // offset 1, ending right after the match with no final literal sequence.
    const malformed = "\x04\x22\x4d\x18\x60\x40\x82\x04\x00\x00\x00" ++
        "\x10A\x01\x00" ++ "\x00\x00\x00\x00";
    try frameDecodeErr(malformed, 5, error.DecompressionFailed);

    // Missing EndMark after a complete block.
    const no_end_mark = "\x04\x22\x4d\x18\x60\x40\x82\x0b\x00\x00\x80hello world";
    try frameDecodeErr(no_end_mark, 11, error.Truncated);
}

test "golden frame decode: a decoded block over the declared maximum" {
    // docs/specs/lz4-frame-format.md, "Frame Descriptor — Block Maximum Size":
    // a decoder rejects a compressed block whose decoded output exceeds the
    // declared maximum (64 KiB at ID 4).
    const gpa = testing.allocator;
    var raw_block: [262]u8 = undefined;
    raw_block[0] = 0x1f;
    raw_block[1] = 'A';
    raw_block[2] = 1;
    raw_block[3] = 0;
    var at: usize = 4;
    var remaining: usize = 65517;
    while (remaining >= 255) : (remaining -= 255) {
        raw_block[at] = 255;
        at += 1;
    }
    raw_block[at] = @intCast(remaining);
    at += 1;
    raw_block[at] = 0x00;
    at += 1;
    try testing.expectEqual(@as(usize, 262), at);

    var frame_bytes: [7 + 4 + 262 + 4]u8 = undefined;
    internal.constant.copyInto("\x04\x22\x4d\x18\x60\x40\x82", frame_bytes[0..7]);
    frame.writeBlockHeader(frame_bytes[7..], .compressed, @intCast(at));
    fastmem.copy(u8, frame_bytes[11..][0..at], raw_block[0..at]);
    frame.writeEndMark(frame_bytes[11 + at ..]);

    const target = try gpa.alloc(u8, 65537 + guard_len);
    defer gpa.free(target);
    sentinel.fill(target);
    try testing.expectError(error.BlockTooLarge, decodeFrame(&frame_bytes, target[0..65537]));
    for (target[65537..], 65537..) |byte, i| {
        try testing.expectEqual(sentinel.at(i), byte);
    }
}

test "golden frame decode: linked offset 65,535 and linked history boundary" {
    // docs/specs/lz4-frame-format.md, "Frame Descriptor — Block Independence
    // flag": linked blocks may reference previous blocks up to the 64 KB LZ4
    // window; offset 65,535 is the format maximum.
    const gpa = testing.allocator;
    const block1_len = 65536;
    const block2_len = 9;
    const total = 7 + 4 + block1_len + 4 + block2_len + 4;
    const source = try gpa.alloc(u8, total);
    defer gpa.free(source);
    var at: usize = 0;
    internal.constant.copyInto("\x04\x22\x4d\x18\x40\x40\xc0", source[at..][0..7]);
    at += 7;
    frame.writeBlockHeader(source[at..], .uncompressed, block1_len);
    at += 4;
    fastmem.set(u8, source[at..][0..block1_len], 'A');
    internal.constant.copyInto("WXYZ", source[at + 1 ..][0..4]);
    at += block1_len;
    frame.writeBlockHeader(source[at..], .compressed, block2_len);
    at += 4;
    internal.constant.copyInto("\x00\xff\xff\x50abcde", source[at..][0..block2_len]);
    at += block2_len;
    frame.writeEndMark(source[at..]);
    at += 4;
    try testing.expectEqual(total, at);

    const target = try gpa.alloc(u8, block1_len + block2_len + guard_len);
    defer gpa.free(target);
    sentinel.fill(target);
    const n = try decodeFrame(source, target[0 .. block1_len + block2_len]);
    try testing.expectEqual(@as(usize, block1_len + block2_len), n);
    try testing.expectEqualSlices(u8, "WXYZ", target[block1_len..][0..4]);
    try testing.expectEqualSlices(u8, "WXYZabcde", target[block1_len..][0..9]);
    try testing.expectEqual(@as(u8, 'A'), target[0]);
    try sentinel.expect(target, n);
}

test "golden frame decode: block size IDs 4..7 with a 100 KB block" {
    // docs/specs/lz4-frame-format.md, "Frame Descriptor — Block Maximum Size":
    // IDs 4..7 decode; a block over the declared maximum is BlockTooLarge.
    const gpa = testing.allocator;
    const data_len = 100 * 1024;
    const source = try gpa.alloc(u8, 7 + 4 + data_len + 4);
    defer gpa.free(source);
    const target = try gpa.alloc(u8, data_len + guard_len);
    defer gpa.free(target);
    var header_bytes: [frame.max_header_len]u8 = undefined;

    inline for (.{ 4, 5, 6, 7 }) |id| {
        const header: frame.Header = .{
            .block_independent = true,
            .block_checksum = false,
            .content_size = null,
            .content_checksum = false,
            .dict_id = null,
            .block_size_id = id,
            .block_max_size = frame.blockSizeBytes(id).?,
        };
        const hlen = frame.writeHeader(&header_bytes, header);
        fastmem.copy(u8, source[0..hlen], header_bytes[0..hlen]);
        frame.writeBlockHeader(source[hlen..], .uncompressed, data_len);
        fastmem.set(u8, source[hlen + 4 ..][0..data_len], @intCast('a' + id));
        frame.writeEndMark(source[hlen + 4 + data_len ..]);
        const frame_len = hlen + 4 + data_len + 4;
        sentinel.fill(target);
        if (id == 4) {
            try testing.expectError(
                error.BlockTooLarge,
                decodeFrame(source[0..frame_len], target[0..data_len]),
            );
        } else {
            const n = try decodeFrame(source[0..frame_len], target[0..data_len]);
            try testing.expectEqual(data_len, n);
            try testing.expectEqual(@as(u8, @intCast('a' + id)), target[0]);
            try testing.expectEqual(@as(u8, @intCast('a' + id)), target[data_len - 1]);
            try sentinel.expect(target, n);
        }
    }
}

test "golden frame decode: block maximum at the declared limit" {
    // docs/specs/lz4-frame-format.md, "Data Blocks — Block Size": a block
    // equals Block_Maximum_Size at IDs 4 and 5 decodes.
    const gpa = testing.allocator;
    inline for (.{ 4, 5 }) |id| {
        const limit = frame.blockSizeBytes(id).?;
        const data = try gpa.alloc(u8, limit);
        defer gpa.free(data);
        fastmem.set(u8, data, 0x5a);
        var header_bytes: [frame.max_header_len]u8 = undefined;
        const header: frame.Header = .{
            .block_independent = true,
            .block_checksum = false,
            .content_size = null,
            .content_checksum = false,
            .dict_id = null,
            .block_size_id = id,
            .block_max_size = limit,
        };
        const hlen = frame.writeHeader(&header_bytes, header);
        const source = try gpa.alloc(u8, hlen + 4 + limit + 4);
        defer gpa.free(source);
        fastmem.copy(u8, source[0..hlen], header_bytes[0..hlen]);
        frame.writeBlockHeader(source[hlen..], .uncompressed, @intCast(limit));
        fastmem.copy(u8, source[hlen + 4 ..][0..limit], data);
        frame.writeEndMark(source[hlen + 4 + limit ..]);
        const target = try gpa.alloc(u8, limit + guard_len);
        defer gpa.free(target);
        sentinel.fill(target);
        const n = try decodeFrame(source, target[0..limit]);
        try testing.expectEqual(limit, n);
        try testing.expectEqual(@as(u8, 0x5a), target[0]);
        try testing.expectEqual(@as(u8, 0x5a), target[limit - 1]);
        try sentinel.expect(target, n);
    }
}

test "golden frame decode: skippable frames and truncated skippable data" {
    // docs/specs/lz4-frame-format.md, "Skippable Frames": all 16 magics,
    // 4-byte size, user data skipped; a truncated skippable frame is
    // Truncated (fail closed).
    for (0..16) |index| {
        var source: [8 + 3 + 11]u8 = undefined;
        const magic_value: u32 = frame.skippable_magic_base + @as(u32, @intCast(index));
        common.writeInt(u32, source[0..4], magic_value);
        common.writeInt(u32, source[4..8], 3);
        internal.constant.copyInto("xyz", source[8..11]);
        internal.constant.copyInto("\x04\x22\x4d\x18\x60\x40\x82\x00\x00\x00\x00", source[11..]);
        try frameDecodeOk(&source, "");
        // skippable-only flow decodes zero bytes.
        try frameDecodeOk(source[0..11], "");
    }
    var only_header: [8]u8 = undefined;
    common.writeInt(u32, only_header[0..4], frame.skippable_magic_base);
    common.writeInt(u32, only_header[4..8], 10);
    for (1..8) |prefix| {
        try frameDecodeErr(only_header[0..prefix], 0, error.Truncated);
    }
    const full_skippable = "\x50\x2a\x4d\x18\x0a\x00\x00\x00" ++ "0123456789";
    for (8..full_skippable.len) |prefix| {
        try frameDecodeErr(full_skippable[0..prefix], 0, error.Truncated);
    }
    try frameDecodeOk(full_skippable, "");
    // A skippable size 0xFFFFFFFF against a short input is Truncated without
    // allocating for the declared size.
    const huge_declared = "\x50\x2a\x4d\x18\xff\xff\xff\xff" ++ "short";
    try frameDecodeErr(huge_declared, 0, error.Truncated);
}

/// Decode `source` with the one-shot decoder into an exact-size sentinel
/// buffer and expect `want`.
fn frameFixtureOk(source: []const u8, want: []const u8) !void {
    const gpa = testing.allocator;
    const buffer = try gpa.alloc(u8, want.len + guard_len);
    defer gpa.free(buffer);
    sentinel.fill(buffer);
    const n = try decodeFrame(source, buffer[0..want.len]);
    try testing.expectEqual(want.len, n);
    try testing.expectEqualSlices(u8, want, buffer[0..n]);
    try sentinel.expect(buffer, n);
}

test "golden frame fixtures: CLI v1.10.0 frames decode exactly" {
    // docs/specs/lz4-frame-format.md, "General Structure of LZ4 Frame
    // format", "Frame Descriptor", "Data Blocks", "Skippable Frames". The
    // fixtures were generated with the pinned CLI 1.10.0 (argv in AGENTS.md):
    // `lz4 -c FILE`, `--no-frame-crc`, `--content-size`, `-BX`, `-9`, and
    // `-BD -B4` on the 72,000-byte shape. Every decode is sentinel-checked.
    const gpa = testing.allocator;
    const phrase = "the quick brown fox jumps over the lazy dog. ";
    const text1k = try gpa.alloc(u8, 1024);
    defer gpa.free(text1k);
    for (text1k, 0..) |*byte, i| byte.* = phrase[i % phrase.len];
    const text72k = try gpa.alloc(u8, 72_000);
    defer gpa.free(text72k);
    for (text72k, 0..) |*byte, i| byte.* = phrase[i % phrase.len];

    try frameFixtureOk(fixtures.frame_empty_lz4, "");
    try frameFixtureOk(fixtures.frame_text_default_lz4, text1k);
    try frameFixtureOk(fixtures.frame_text_nocrc_lz4, text1k);
    try frameFixtureOk(fixtures.frame_text_contentsize_lz4, text1k);
    try frameFixtureOk(fixtures.frame_text_blockcrc_lz4, text1k);
    try frameFixtureOk(fixtures.frame_text_hc9_lz4, text1k);
    try frameFixtureOk(fixtures.frame_text_linked_b4_lz4, text72k);
    // One-shot decode reads one standard frame and ignores trailing bytes:
    // the multi-member fixture starts with `first member\n`.
    try frameFixtureOk(fixtures.frame_multi_member_lz4, "first member\n");

    const header = try frame.parseHeader(fixtures.frame_text_linked_b4_lz4);
    try testing.expect(!header.block_independent);
    try testing.expect(header.content_checksum);
    try testing.expectEqual(@as(?u64, null), header.content_size);
    const hc_header = try frame.parseHeader(fixtures.frame_text_hc9_lz4);
    try testing.expect(hc_header.block_independent);
    try testing.expect(hc_header.content_checksum);
}
