//! LZ4 frame wire primitives: magic and flag constants, the frame descriptor
//! encoder and parser, the block header and EndMark helpers, and the frame
//! error vocabulary. The streaming and one-shot layers build on these, and the
//! format tests cite `docs/specs/lz4-frame-format.md` by heading (the frame
//! document has no numbered sections).
//!
//! All multi-byte fields are little-endian; the content checksum's endianness
//! is unstated in the spec, and every reference writes it little-endian (note
//! T1).

const std = @import("std");
const testing = std.testing;

const common = @import("common.zig");
const readInt = common.readInt;
const writeInt = common.writeInt;
const xxh32 = @import("xxh32.zig");

/// Frame magic (`"General Structure of LZ4 Frame format — Magic Number"`).
pub const magic: u32 = 0x184D_2204;
/// Legacy "LZ4Demo" magic (`"Legacy frame — Magic Number"`); refused.
pub const legacy_magic: u32 = 0x184C_2102;
/// Skippable magic base: `0x184D2A50`..`0x184D2A5F` (`"Skippable Frames —
/// Magic Number"`). The low nibble is masked, never compared by a shifted
/// byte (the pierrec range bug, note T7).
pub const skippable_magic_base: u32 = 0x184D_2A50;
pub const skippable_magic_mask: u32 = 0xFFFF_FFF0;

/// The shortest frame header: magic (4) + FLG + BD + HC (3).
pub const min_header_len: usize = 7;
/// The longest frame header: magic + FLG + BD + content size (8) + DictID (4)
/// + HC (`"Frame Descriptor"` table: 3 to 15 descriptor bytes).
pub const max_header_len: usize = 19;
/// The largest block maximum size (`"Frame Descriptor — Block Maximum Size"`):
/// ID 7 is 4 MB.
pub const max_frame_block_size: usize = 4 * 1024 * 1024;

/// FLG byte bits (`"Frame Descriptor — FLG byte"`).
pub const flg_version_mask: u8 = 0xC0;
pub const flg_version_one: u8 = 0x40;
pub const flg_block_independent: u8 = 0x20;
pub const flg_block_checksum: u8 = 0x10;
pub const flg_content_size: u8 = 0x08;
pub const flg_content_checksum: u8 = 0x04;
pub const flg_reserved: u8 = 0x02;
pub const flg_dict_id: u8 = 0x01;

/// BD byte bits (`"Frame Descriptor — BD byte"`).
pub const bd_reserved_high: u8 = 0x80;
pub const bd_block_size_shift: u3 = 4;
pub const bd_block_size_mask: u8 = 0x70;
pub const bd_reserved_low: u8 = 0x0F;

/// The smallest valid Block MaxSize ID (`"Frame Descriptor — Block Maximum
/// Size"` table: IDs 0-3 are N/A).
pub const min_block_size_id: u8 = 4;

/// Block Size bit 31: the block is stored uncompressed (`"Data Blocks — Block
/// Size"`).
pub const block_uncompressed_flag: u32 = 0x8000_0000;
/// Bits 30-0: the stored data byte count.
pub const block_size_mask: u32 = 0x7FFF_FFFF;
/// The EndMark value (`"Data Blocks — Block Size"`); distinct from the valid
/// empty uncompressed block `0x80000000`.
pub const end_mark: u32 = 0;

/// The frame-level decode failure vocabulary (note §5.3), composed with the
/// block decoder's `DecompressionFailed`. `BufferTooSmall` is the one-shot
/// target cap; `Reader` replaces it with `StreamTooLong` in its own error set.
pub const DecompressError = error{
    BufferTooSmall,
    Truncated,
    BadMagic,
    LegacyFrameUnsupported,
    BadVersion,
    ReservedBitsSet,
    BadBlockSize,
    BadHeaderChecksum,
    BlockTooLarge,
    DecompressionFailed,
    WrongBlockChecksum,
    WrongChecksum,
    WrongContentSize,
    DictionaryRequired,
};

/// `Reader.Error`: `DecompressError` minus `BufferTooSmall`, plus the
/// interface's `ReadFailed`/`EndOfStream` and the contiguity cap's
/// `StreamTooLong` (note §5.3).
pub const ReaderError = error{
    Truncated,
    BadMagic,
    LegacyFrameUnsupported,
    BadVersion,
    ReservedBitsSet,
    BadBlockSize,
    BadHeaderChecksum,
    BlockTooLarge,
    DecompressionFailed,
    WrongBlockChecksum,
    WrongChecksum,
    WrongContentSize,
    DictionaryRequired,
    StreamTooLong,
    ReadFailed,
    EndOfStream,
};

/// What a 4-byte little-endian magic names.
pub const MagicKind = enum { standard, skippable, legacy, unknown };

/// Classify a magic value: the standard frame, any of the 16 skippable
/// magics, the legacy frame, or anything else.
pub fn classifyMagic(raw: u32) MagicKind {
    if (raw == magic) return .standard;
    if ((raw & skippable_magic_mask) == skippable_magic_base) return .skippable;
    if (raw == legacy_magic) return .legacy;
    return .unknown;
}

/// The byte size for a Block MaxSize ID 4..7, or null for an invalid ID.
pub fn blockSizeBytes(id: u8) ?usize {
    return switch (id) {
        4 => 64 * 1024,
        5 => 256 * 1024,
        6 => 1024 * 1024,
        7 => 4 * 1024 * 1024,
        else => null,
    };
}

/// The descriptor length implied by the FLG byte, including magic and the HC
/// byte: 7, 11, 15, or 19.
pub fn headerLenFromFlg(flg: u8) usize {
    var len = min_header_len;
    if (flg & flg_content_size != 0) len += 8;
    if (flg & flg_dict_id != 0) len += 4;
    return len;
}

/// `(xxh32(descriptor, seed 0) >> 8) & 0xFF` (`"Frame Descriptor — Header
/// Checksum"`). `descriptor` is FLG through the last optional field: magic
/// and the HC byte themselves are excluded.
pub fn headerChecksum(descriptor: []const u8) u8 {
    return @truncate(xxh32.hash(0, descriptor) >> 8);
}

/// XXH32 of the original decoded content, seed zero (`"General Structure —
/// Content Checksum"`).
pub fn contentChecksum(content: []const u8) u32 {
    return xxh32.hash(0, content);
}

/// XXH32 of a raw stored block, seed zero (`"Data Blocks — Block checksum"`).
pub fn blockChecksum(raw_block: []const u8) u32 {
    return xxh32.hash(0, raw_block);
}

/// A parsed or to-be-written frame descriptor. `content_size` and `dict_id`
/// are `null` when their flag is clear; a present content size of zero is
/// `0`, not `null`, and is accepted on parse (the spec allows it).
pub const Header = struct {
    block_independent: bool,
    block_checksum: bool,
    content_size: ?u64,
    content_checksum: bool,
    dict_id: ?u32,
    block_size_id: u8,
    block_max_size: usize,
};

/// Write a frame header (magic, descriptor, HC) into `target`, which must
/// hold `headerLenFromFlg` bytes for the resulting flags, and return its
/// length. Asserts the block size ID is 4..7.
pub fn writeHeader(target: []u8, header: Header) usize {
    std.debug.assert(header.block_size_id >= min_block_size_id);
    std.debug.assert(header.block_size_id <= 7);
    std.debug.assert(blockSizeBytes(header.block_size_id) != null);

    var flg: u8 = flg_version_one;
    if (header.block_independent) flg |= flg_block_independent;
    if (header.block_checksum) flg |= flg_block_checksum;
    if (header.content_size != null) flg |= flg_content_size;
    if (header.content_checksum) flg |= flg_content_checksum;
    if (header.dict_id != null) flg |= flg_dict_id;

    const len = headerLenFromFlg(flg);
    std.debug.assert(target.len >= len);
    writeInt(u32, target[0..4], magic);
    target[4] = flg;
    target[5] = @as(u8, header.block_size_id) << bd_block_size_shift;

    var cursor: usize = 6;
    if (header.content_size) |size| {
        writeInt(u64, target[cursor..][0..8], size);
        cursor += 8;
    }
    if (header.dict_id) |id| {
        writeInt(u32, target[cursor..][0..4], id);
        cursor += 4;
    }
    target[cursor] = headerChecksum(target[4..cursor]);
    return cursor + 1;
}

/// Parse and validate one frame header from `source`, which must start with
/// the magic. Returns `Truncated` when the source ends inside the header,
/// `BadMagic` for a non-standard magic, `LegacyFrameUnsupported` for the
/// legacy magic, `BadVersion`, `ReservedBitsSet`, `BadBlockSize`,
/// `BadHeaderChecksum`, and `DictionaryRequired` when the DictID flag is set
/// (no dictionary support). A frame may set the content size flag with value
/// zero; that parses as `content_size = 0`.
pub fn parseHeader(source: []const u8) DecompressError!Header {
    if (source.len < 4) return error.Truncated;
    const raw_magic = readInt(u32, source[0..4]);
    switch (classifyMagic(raw_magic)) {
        .standard => {},
        .legacy => return error.LegacyFrameUnsupported,
        .skippable, .unknown => return error.BadMagic,
    }
    if (source.len < 6) return error.Truncated;
    const flg = source[4];
    const bd = source[5];
    const total = headerLenFromFlg(flg);
    if (source.len < total) return error.Truncated;

    // The reference checks the FLG reserved bit, then the version, and the BD
    // reserved bits around the block size ID (`lz4frame.c:1390-1415`).
    if (flg & flg_reserved != 0) return error.ReservedBitsSet;
    if (flg & flg_version_mask != flg_version_one) return error.BadVersion;
    if (bd & bd_reserved_high != 0) return error.ReservedBitsSet;
    const block_size_id = (bd & bd_block_size_mask) >> bd_block_size_shift;
    if (block_size_id < min_block_size_id) return error.BadBlockSize;
    if (bd & bd_reserved_low != 0) return error.ReservedBitsSet;

    const hc = source[total - 1];
    if (headerChecksum(source[4 .. total - 1]) != hc) return error.BadHeaderChecksum;

    var cursor: usize = 6;
    var content_size: ?u64 = null;
    if (flg & flg_content_size != 0) {
        content_size = readInt(u64, source[cursor..][0..8]);
        cursor += 8;
    }
    var dict_id: ?u32 = null;
    if (flg & flg_dict_id != 0) {
        dict_id = readInt(u32, source[cursor..][0..4]);
        cursor += 4;
    }
    if (dict_id != null) return error.DictionaryRequired;

    const block_max_size = blockSizeBytes(block_size_id) orelse unreachable;
    return .{
        .block_independent = flg & flg_block_independent != 0,
        .block_checksum = flg & flg_block_checksum != 0,
        .content_size = content_size,
        .content_checksum = flg & flg_content_checksum != 0,
        .dict_id = null,
        .block_size_id = block_size_id,
        .block_max_size = block_max_size,
    };
}

/// A data block header's kind (`"Data Blocks — Block Size"`).
pub const BlockKind = enum { compressed, uncompressed, end_mark };

/// A parsed 4-byte block size word.
pub const BlockHeader = struct {
    kind: BlockKind,
    size: u32,
};

/// Split a little-endian block size word: zero is the EndMark, bit 31 set is
/// an uncompressed block (including the valid empty block `0x80000000`), and
/// otherwise the block is LZ4-compressed.
pub fn parseBlockHeader(raw: u32) BlockHeader {
    if (raw == end_mark) return .{ .kind = .end_mark, .size = 0 };
    if (raw & block_uncompressed_flag != 0) {
        return .{ .kind = .uncompressed, .size = raw & block_size_mask };
    }
    return .{ .kind = .compressed, .size = raw };
}

/// Write a 4-byte little-endian block size word. `kind` must be a data block
/// (`compressed` or `uncompressed`); `size` is its stored byte count. The
/// EndMark has its own writer.
pub fn writeBlockHeader(target: []u8, kind: BlockKind, size: u32) void {
    std.debug.assert(kind != .end_mark);
    std.debug.assert(size <= block_size_mask);
    std.debug.assert(target.len >= 4);
    const raw = size | (if (kind == .uncompressed) block_uncompressed_flag else 0);
    writeInt(u32, target[0..4], raw);
}

/// Write the 4-byte EndMark (`0x00000000`) into `target`.
pub fn writeEndMark(target: []u8) void {
    std.debug.assert(target.len >= 4);
    writeInt(u32, target[0..4], end_mark);
}

test "frame: header checksum vectors" {
    // docs/specs/lz4-frame-format.md, "Frame Descriptor — Header Checksum".
    try testing.expectEqual(@as(u8, 0x82), headerChecksum("\x60\x40"));
    try testing.expectEqual(@as(u8, 0xA7), headerChecksum("\x64\x40"));
    try testing.expectEqual(@as(u8, 0xAD), headerChecksum("\x70\x40"));
    try testing.expectEqual(
        @as(u8, 0x31),
        headerChecksum("\x68\x40\x94\x11\x00\x00\x00\x00\x00\x00"),
    );
    try testing.expectEqual(
        @as(u8, 0x0A),
        headerChecksum("\x69\x40\x3c\x00\x00\x00\x00\x00\x00\x00\x34\x12\x00\x00"),
    );
}

test "frame: writeHeader and parseHeader round-trip every flag" {
    // docs/specs/lz4-frame-format.md, "Frame Descriptor" and its flag
    // subheadings: FLG bits 7-6 version 01, B.Indep bit 5, B.Checksum bit 4,
    // C.Size bit 3, C.Checksum bit 2, reserved bit 1 zero, DictID bit 0.
    inline for (.{ false, true }) |independent| {
        inline for (.{ false, true }) |block_checksum| {
            inline for (.{ false, true }) |content_checksum| {
                inline for (.{ 4, 5, 6, 7 }) |id| {
                    const header: Header = .{
                        .block_independent = independent,
                        .block_checksum = block_checksum,
                        .content_size = if (content_checksum) 11 else null,
                        .content_checksum = content_checksum,
                        .dict_id = null,
                        .block_size_id = id,
                        .block_max_size = blockSizeBytes(id).?,
                    };
                    var bytes: [max_header_len]u8 = undefined;
                    const len = writeHeader(&bytes, header);
                    const parsed = try parseHeader(bytes[0..len]);
                    try testing.expectEqual(independent, parsed.block_independent);
                    try testing.expectEqual(block_checksum, parsed.block_checksum);
                    try testing.expectEqual(content_checksum, parsed.content_checksum);
                    try testing.expectEqual(header.content_size, parsed.content_size);
                    try testing.expectEqual(@as(?u32, null), parsed.dict_id);
                    try testing.expectEqual(@as(u8, id), parsed.block_size_id);
                    try testing.expectEqual(blockSizeBytes(id).?, parsed.block_max_size);
                    try testing.expectEqual(len, headerLenFromFlg(bytes[4]));
                }
            }
        }
    }
}

test "frame: the minimal empty frame header bytes" {
    // docs/specs/lz4-frame-format.md, "General Structure of LZ4 Frame format":
    // magic 04 22 4d 18, descriptor 60 40, HC 82.
    const header: Header = .{
        .block_independent = true,
        .block_checksum = false,
        .content_size = null,
        .content_checksum = false,
        .dict_id = null,
        .block_size_id = 4,
        .block_max_size = 64 * 1024,
    };
    var bytes: [max_header_len]u8 = undefined;
    const len = writeHeader(&bytes, header);
    try testing.expectEqual(@as(usize, 7), len);
    try testing.expectEqualSlices(u8, "\x04\x22\x4d\x18\x60\x40\x82", bytes[0..len]);
}

test "frame: content size zero is present and valid" {
    // docs/specs/lz4-frame-format.md, "Frame Descriptor — Content Size":
    // "It can be skipped by a decoder, or used to validate content
    // correctness"; zero is a valid unsigned 8-byte value.
    const header: Header = .{
        .block_independent = true,
        .block_checksum = false,
        .content_size = 0,
        .content_checksum = false,
        .dict_id = null,
        .block_size_id = 4,
        .block_max_size = 64 * 1024,
    };
    var bytes: [max_header_len]u8 = undefined;
    const len = writeHeader(&bytes, header);
    try testing.expectEqual(@as(usize, 15), len);
    try testing.expectEqual(@as(u8, flg_content_size), bytes[4] & flg_content_size);
    const parsed = try parseHeader(bytes[0..len]);
    try testing.expectEqual(@as(?u64, 0), parsed.content_size);
}

test "frame: header corruption is refused with its named error" {
    // docs/specs/lz4-frame-format.md, "Frame Descriptor — Reserved bits",
    // "Version Number", "Block Maximum Size", "Header Checksum", "Dictionary
    // ID flag", and "Legacy frame — Magic Number".
    const base = [_]u8{ 0x04, 0x22, 0x4d, 0x18, 0x60, 0x40, 0x82 };

    for (0..base.len) |prefix| {
        try testing.expectError(error.Truncated, parseHeader(base[0..prefix]));
    }
    var bad = base;
    bad[0] = 0x00;
    try testing.expectError(error.BadMagic, parseHeader(&bad));
    var legacy = base;
    writeInt(u32, legacy[0..4], legacy_magic);
    try testing.expectError(error.LegacyFrameUnsupported, parseHeader(&legacy));
    var skippable = base;
    writeInt(u32, skippable[0..4], skippable_magic_base);
    try testing.expectError(error.BadMagic, parseHeader(&skippable));

    var version = base;
    version[4] = 0x00 | (version[4] & 0x3f);
    try testing.expectError(error.BadVersion, parseHeader(&version));
    version[4] = 0x80 | (version[4] & 0x3f);
    try testing.expectError(error.BadVersion, parseHeader(&version));

    var reserved_flg = base;
    reserved_flg[4] |= flg_reserved;
    try testing.expectError(error.ReservedBitsSet, parseHeader(&reserved_flg));

    var reserved_bd_high = base;
    reserved_bd_high[5] |= bd_reserved_high;
    try testing.expectError(error.ReservedBitsSet, parseHeader(&reserved_bd_high));

    var reserved_bd_low = base;
    reserved_bd_low[5] |= bd_reserved_low;
    try testing.expectError(error.ReservedBitsSet, parseHeader(&reserved_bd_low));

    inline for (.{ 0, 1, 2, 3 }) |id| {
        var bad_id = base;
        bad_id[5] = @as(u8, id) << 4;
        bad_id[6] = headerChecksum(bad_id[4..6]);
        try testing.expectError(error.BadBlockSize, parseHeader(&bad_id));
    }

    var bad_hc = base;
    bad_hc[6] ^= 0x01;
    try testing.expectError(error.BadHeaderChecksum, parseHeader(&bad_hc));

    // FLG 0x61 = version + independent + DictID; valid HC, rejected for lack
    // of a dictionary API (`"Frame Descriptor — Dictionary ID"`).
    var dict_frame: [11]u8 = undefined;
    writeInt(u32, dict_frame[0..4], magic);
    dict_frame[4] = flg_version_one | flg_block_independent | flg_dict_id;
    dict_frame[5] = @as(u8, 4) << bd_block_size_shift;
    writeInt(u32, dict_frame[6..10], 0xDEAD_BEEF);
    dict_frame[10] = headerChecksum(dict_frame[4..10]);
    try testing.expectError(error.DictionaryRequired, parseHeader(&dict_frame));
}

test "frame: magic classification covers all 16 skippable values" {
    // docs/specs/lz4-frame-format.md, "Skippable Frames — Magic Number":
    // 0x184D2A50 to 0x184D2A5F; the mask must reject 0x184D2A4F and
    // 0x184D2A60 (the pierrec range bug, note T7).
    try testing.expectEqual(MagicKind.standard, classifyMagic(magic));
    try testing.expectEqual(MagicKind.legacy, classifyMagic(legacy_magic));
    try testing.expectEqual(MagicKind.unknown, classifyMagic(0));
    try testing.expectEqual(MagicKind.unknown, classifyMagic(skippable_magic_base - 1));
    try testing.expectEqual(MagicKind.unknown, classifyMagic(0x184D_2A60));
    var value: u32 = skippable_magic_base;
    while (value <= 0x184D_2A5F) : (value += 1) {
        try testing.expectEqual(MagicKind.skippable, classifyMagic(value));
    }
}

test "frame: block size words, EndMark, and block size table" {
    // docs/specs/lz4-frame-format.md, "Data Blocks — Block Size" and "Frame
    // Descriptor — Block Maximum Size".
    try testing.expectEqual(BlockKind.end_mark, parseBlockHeader(end_mark).kind);
    const empty_uncompressed = parseBlockHeader(block_uncompressed_flag);
    try testing.expectEqual(BlockKind.uncompressed, empty_uncompressed.kind);
    try testing.expectEqual(@as(u32, 0), empty_uncompressed.size);
    const compressed = parseBlockHeader(123);
    try testing.expectEqual(BlockKind.compressed, compressed.kind);
    try testing.expectEqual(@as(u32, 123), compressed.size);
    const stored = parseBlockHeader(block_uncompressed_flag | 123);
    try testing.expectEqual(BlockKind.uncompressed, stored.kind);
    try testing.expectEqual(@as(u32, 123), stored.size);

    var word: [4]u8 = undefined;
    writeBlockHeader(&word, .compressed, 123);
    try testing.expectEqual(@as(u32, 123), readInt(u32, &word));
    writeBlockHeader(&word, .uncompressed, 0);
    try testing.expectEqual(@as(u32, 0x8000_0000), readInt(u32, &word));
    writeEndMark(&word);
    try testing.expectEqual(@as(u32, 0), readInt(u32, &word));

    try testing.expectEqual(@as(?usize, null), blockSizeBytes(0));
    try testing.expectEqual(@as(?usize, null), blockSizeBytes(3));
    try testing.expectEqual(@as(?usize, 65536), blockSizeBytes(4));
    try testing.expectEqual(@as(?usize, 262144), blockSizeBytes(5));
    try testing.expectEqual(@as(?usize, 1048576), blockSizeBytes(6));
    try testing.expectEqual(@as(?usize, 4194304), blockSizeBytes(7));
    try testing.expectEqual(max_frame_block_size, blockSizeBytes(7).?);
}
