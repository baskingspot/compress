//! The `.xz` container layer (`docs/specs/xz-file-format.txt`): the Stream
//! Header and Footer, the Block Header, VLI integers, Block/Index padding,
//! the Index verification in constant memory, and the shared decode engine.
//!
//! `Decoder(IO)` walks one Stream — Header, zero or more Blocks, Index,
//! Footer — over an input/output host `IO`. The host supplies the byte source
//! (`readByte`, `readExact`, `takeChunk`) and the decoded-data sink (`room`,
//! `writeByte`, `writeSlice`, `writeMatch`, `get`, `total`,
//! `producedSinceReset`, `resetDictionary`, `beginBlock`, `checkMatches`,
//! `shouldPause`, `uncompressedBatch`). `decode.OneShotIo` is the one-shot
//! host (a source slice, `target` as the linear history window);
//! `Reader.RingIO` is the streaming host (an `Io.Reader`, a dictionary ring,
//! and a serving region). The engine pauses between LZMA symbols when the
//! serving room cannot hold the next one, so the same body serves both.
//!
//! Format: docs/specs/xz-file-format.txt. The LZMA2 chunk wire rules are
//! liblzma 5.8.4's (`src/liblzma/lzma/lzma2_decoder.c`), cited in
//! `lzma2.zig`.

const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;
const assert = std.debug.assert;
const mem = std.mem;
const testing = std.testing;

const internal = @import("../internal/root.zig");
const crc32 = internal.crc32;
const int = internal.int.little;
const readInt = int.readInt;
const writeInt = int.writeInt;
const check = @import("check.zig");
const lzma = @import("lzma.zig");
const lzma2 = @import("lzma2.zig");
const range = @import("range.zig");

/// The Stream Header Magic Bytes (`§2.1.1.1`): FD 37 7A 58 5A 00.
pub const header_magic = [_]u8{ 0xfd, '7', 'z', 'X', 'Z', 0x00 };
/// The Stream Footer Magic Bytes (`§2.1.2.4`): "YZ".
pub const footer_magic = [_]u8{ 'Y', 'Z' };
/// Stream Header length: Magic (6) + Stream Flags (2) + CRC32 (4) (`§2.1.1`).
pub const header_len = 12;
/// Stream Footer length: CRC32 (4) + Backward Size (4) + Flags (2) + Magic (2)
/// (`§2.1.2`).
pub const footer_len = 12;
/// The Block Header maximum: byte 0xFF means `(0xFF + 1) * 4 = 1024` bytes
/// (`§3.1.1`).
pub const block_header_max = 1024;
/// The largest VLI value: 63 bits (`§1.2`).
pub const max_vli: u64 = (1 << 63) - 1;
/// `UNPADDED_SIZE_MAX` = `max_vli` rounded down to four (`§4.3.1`).
pub const max_unpadded: u64 = max_vli & ~@as(u64, 3);
/// The maximum Index size: 16 GiB (`§2.1`).
pub const max_backward_size: u64 = 1 << 34;
/// The LZMA2 Filter ID (`§5.3.1`).
pub const lzma2_filter_id: u64 = 0x21;

/// The one-shot and engine error vocabulary: every named format error plus
/// the host-only names (`BufferTooSmall`, `DictionaryTooLarge`,
/// `StreamTooLong`, `ReadFailed`, `EndOfStream`). `decode.DecompressError`
/// and `Reader.Error` are exact subsets, asserted at comptime in each file.
pub const Error = error{
    /// The one-shot target cannot hold the decoded Stream.
    BufferTooSmall,
    /// The Block's LZMA2 dictionary exceeds the Reader buffer's `dict_len`.
    DictionaryTooLarge,
    /// A contiguous read past the Reader's serving region.
    StreamTooLong,
    /// The input ended before the Stream did (empty input included).
    Truncated,
    /// A VLI is non-minimal or longer than nine bytes (`§1.2`).
    BadVli,
    /// Stream Header Magic Bytes mismatch (`§2.1.1.1`).
    BadMagic,
    /// Stream Footer Magic Bytes mismatch (`§2.1.2.4`).
    BadFooterMagic,
    /// Stream Flags byte 0 nonzero or reserved bits set (`§2.1.1.2`).
    BadStreamFlags,
    /// A reserved Check ID (`§2.1.1.2`, `§3.4`).
    UnsupportedCheck,
    /// Stream Header CRC32 mismatch (`§2.1.1.3`).
    WrongStreamHeaderChecksum,
    /// Stream Footer CRC32 mismatch (`§2.1.2.1`).
    WrongStreamFooterChecksum,
    /// Footer Backward Size does not match the Index size (`§2.1.2.2`).
    BadBackwardSize,
    /// Footer Stream Flags differ from the Header's (`§2.1.2.3`).
    WrongStreamFlags,
    /// Reserved Block Flags bits, Filter Flags that run out of header, or an
    /// invalid Compressed Size (`§3.1.2`-`§3.1.5`).
    BadBlockHeader,
    /// A nonzero byte in Header, Block, or Index padding, or Stream Padding
    /// not a multiple of four null bytes (`§3.1.6`, `§3.3`, `§4.4`, `§2.2`).
    BadPadding,
    /// A Block filter list other than one LZMA2 filter (`§5.3.1`).
    UnsupportedFilter,
    /// An LZMA2 filter property byte with reserved bits or a dictionary code
    /// above 40 (`§5.3.1`).
    BadFilterProperties,
    /// The Block Header's Compressed Size disagrees with the LZMA2 stream
    /// (`§3.1.3`).
    WrongBlockSize,
    /// The Block Header's Uncompressed Size disagrees with the Block's output
    /// (`§3.1.4`).
    WrongUncompressedSize,
    /// Block Header CRC32 mismatch (`§3.1.7`).
    WrongBlockHeaderChecksum,
    /// The Block Check does not match the uncompressed data (`§3.4`).
    WrongChecksum,
    /// Index CRC32 mismatch (`§4.5`).
    WrongIndexChecksum,
    /// An Index Unpadded Size out of range, or a size total above `2^63 - 1`
    /// (`§4.3.1`, `§2.1`).
    BadIndex,
    /// The Index record count or sizes differ from the real Blocks (`§4.2`,
    /// `§4.3`).
    IndexMismatch,
    /// A reserved LZMA2 control byte (`lzma2_decoder.c`).
    BadLzma2Control,
    /// The LZMA2 dictionary/property reset sequence is violated
    /// (`lzma2_decoder.c`).
    BadLzma2Reset,
    /// The LZMA properties byte is invalid or outside LZMA2's `lc + lp <= 4`
    /// range (`lzma_decoder.c`, `lzma_common.h`).
    BadLzmaProperties,
    /// The range decoder's first byte is nonzero (`lzma-specification.txt`,
    /// Range Decoder).
    InvalidRangeCode,
    /// The range decoder finished with a nonzero code, or the LZMA stream
    /// breaks a decoding invariant.
    CorruptInput,
    /// A match distance exceeds the dictionary or the decoded history.
    BadMatchDistance,
    /// An LZMA-level end marker inside an LZMA2 chunk.
    UnexpectedEopm,
    /// An LZMA chunk symbol produces more than the chunk's uncompressed size.
    DecompressedSizeMismatch,
    /// An LZMA chunk did not consume exactly its compressed size.
    CompressedSizeMismatch,
    /// The input reader failed (`Io.Reader`'s `ReadFailed`).
    ReadFailed,
    /// The Stream ended cleanly (the Footer verified, or no Stream began in a
    /// `streamAll` walk). Never stored in `err`.
    EndOfStream,
};

/// A parsed Stream Header (`§2.1.1`): its two Stream Flags bytes and the
/// Check kind the low nibble names.
pub const Header = struct {
    flags: [2]u8,
    check: check.Kind,
};

/// Parse and verify the 12-byte Stream Header (`§2.1.1`): the Magic Bytes
/// (`§2.1.1.1`), the CRC32 over the Stream Flags (`§2.1.1.3`; checked before
/// the flags so a corrupt file is distinct from an unsupported one), the
/// reserved flag bits (`§2.1.1.2`), and the Check ID (`§2.1.1.2`).
pub fn parseStreamHeader(bytes: *const [header_len]u8) Error!Header {
    if (!mem.eql(u8, bytes[0..6], &header_magic)) return error.BadMagic;
    const flags = bytes[6..8];
    if (crc32.crc32(0, flags) != readInt(u32, bytes[8..12])) {
        return error.WrongStreamHeaderChecksum;
    }
    if (flags[0] != 0) return error.BadStreamFlags;
    if (flags[1] & 0xf0 != 0) return error.BadStreamFlags;
    const kind = check.Kind.fromId(flags[1] & 0x0f) catch return error.UnsupportedCheck;
    return .{ .flags = .{ flags[0], flags[1] }, .check = kind };
}

/// Verify the 12-byte Stream Footer (`§2.1.2`): its CRC32 over Backward Size
/// and Stream Flags (`§2.1.2.1`), the Stream Flags matching the Header's
/// (`§2.1.2.3`), the Backward Size matching `index_size` (`§2.1.2.2`), and
/// the Footer Magic Bytes last (`§2.1.2.4`).
pub fn checkFooter(bytes: *const [footer_len]u8, header: Header, index_size: u64) Error!void {
    if (crc32.crc32(0, bytes[4..10]) != readInt(u32, bytes[0..4])) {
        return error.WrongStreamFooterChecksum;
    }
    if (bytes[8] != header.flags[0] or bytes[9] != header.flags[1]) {
        return error.WrongStreamFlags;
    }
    const stored = readInt(u32, bytes[4..8]);
    if ((@as(u64, stored) + 1) * 4 != index_size) return error.BadBackwardSize;
    if (bytes[10] != footer_magic[0] or bytes[11] != footer_magic[1]) {
        return error.BadFooterMagic;
    }
}

/// A parsed Block Header (`§3.1`): the declared sizes (when present) and the
/// LZMA2 filter's dictionary size.
pub const BlockHeader = struct {
    header_len: usize,
    compressed_size: ?u64,
    uncompressed_size: ?u64,
    dict_size: u32,
};

/// Parse and verify one complete Block Header (`§3.1`), `header.len` bytes
/// (8..1024, a multiple of 4). The CRC32 over everything before the CRC32
/// field is checked first (`§3.1.7`); then the Block Flags reserved bits
/// (`§3.1.2`), the optional sizes (`§3.1.3`, `§3.1.4`), the Filter Flags list
/// (`§3.1.5`), and the zero Header Padding (`§3.1.6`). Only a single LZMA2
/// filter is accepted; any other filter list is `UnsupportedFilter`.
pub fn parseBlockHeader(header: []const u8, check_size: usize) Error!BlockHeader {
    assert(header.len >= 8);
    assert(header.len <= block_header_max);
    assert(header.len % 4 == 0);
    const content_end = header.len - 4;
    if (crc32.crc32(0, header[0..content_end]) != readInt(u32, header[content_end..][0..4])) {
        return error.WrongBlockHeaderChecksum;
    }
    const flags = header[1];
    if (flags & 0x3c != 0) return error.BadBlockHeader;
    var pos: usize = 2;
    var compressed_size: ?u64 = null;
    if (flags & 0x40 != 0) {
        const size = try parseBlockVli(header[0..content_end], &pos);
        // §3.1.3: Compressed Size MUST be non-zero; the whole Block's
        // Unpadded Size must stay within the 63-bit bound.
        if (size == 0) return error.BadBlockHeader;
        const header_len_u64: u64 = header.len;
        const check_len_u64: u64 = check_size;
        if (size > max_unpadded - header_len_u64 - check_len_u64) {
            return error.BadBlockHeader;
        }
        compressed_size = size;
    }
    var uncompressed_size: ?u64 = null;
    if (flags & 0x80 != 0) {
        uncompressed_size = try parseBlockVli(header[0..content_end], &pos);
    }
    const filter_count: usize = @as(usize, flags & 0x03) + 1;
    var first_id: u64 = 0;
    var first_props_at: usize = 0;
    var first_props_len: u64 = 0;
    var filter_index: usize = 0;
    while (filter_index < filter_count) : (filter_index += 1) {
        const id = try parseBlockVli(header[0..content_end], &pos);
        const props_len = try parseBlockVli(header[0..content_end], &pos);
        if (props_len > content_end - pos) return error.BadBlockHeader;
        if (filter_index == 0) {
            first_id = id;
            first_props_at = pos;
            first_props_len = props_len;
        }
        pos += @intCast(props_len);
    }
    if (filter_count != 1 or first_id != lzma2_filter_id) return error.UnsupportedFilter;
    if (first_props_len != 1) return error.BadFilterProperties;
    const dict_size = try lzma2.dictionarySize(header[first_props_at]);
    while (pos < content_end) : (pos += 1) {
        if (header[pos] != 0) return error.BadPadding;
    }
    return .{
        .header_len = header.len,
        .compressed_size = compressed_size,
        .uncompressed_size = uncompressed_size,
        .dict_size = dict_size,
    };
}

/// Decode one VLI from `content` at `pos.*` (`§1.2`, the spec's `decode`
/// sample): 1..9 bytes, minimal (a multi-byte VLI whose last byte is 0x00 is
/// invalid). Running out of the header's bytes is `BadBlockHeader`; a
/// non-minimal or overlong VLI is `BadVli`.
fn parseBlockVli(content: []const u8, pos: *usize) Error!u64 {
    var value: u64 = 0;
    var i: usize = 0;
    while (i < 9) : (i += 1) {
        if (pos.* >= content.len) return error.BadBlockHeader;
        const byte = content[pos.*];
        pos.* += 1;
        value |= @as(u64, byte & 0x7f) << @intCast(7 * i);
        if (byte & 0x80 == 0) {
            if (byte == 0 and i > 0) return error.BadVli;
            return value;
        }
    }
    return error.BadVli;
}

/// The VLI encoded size of `value` (`§1.2`): 1..9 bytes. Used for the
/// Index's `index_list_size` accounting (`lzma_index_hash`).
fn vliSize(value: u64) u8 {
    var v = value;
    var n: u8 = 1;
    while (v >= 0x80) : (n += 1) v >>= 7;
    return n;
}

/// Fold one `(unpadded_size, uncompressed_size)` pair into an Index hash as
/// two little-endian `u64`s (`§4.3`'s constant-memory hint; liblzma
/// `index_hash.c` hashes the same two 64-bit values).
fn hashPair(sha: *Sha256, unpadded: u64, uncompressed: u64) void {
    var pair: [16]u8 = undefined;
    writeInt(u64, pair[0..8], unpadded);
    writeInt(u64, pair[8..16], uncompressed);
    sha.update(&pair);
}

const Phase = enum {
    stream_header,
    block_start,
    lzma2_control,
    lzma2_lzma,
    lzma2_uncompressed,
    block_padding,
    block_check,
    index,
    footer,
    done,
};

/// The shared decode engine: one `.xz` Stream from Stream Header through
/// Stream Footer, over the host `IO`. `fill` runs until it has output bytes
/// to return, the stream ends cleanly (`error.EndOfStream` with no bytes
/// added), or the host pauses it (`shouldPause` between LZMA symbols).
pub fn Decoder(comptime IO: type) type {
    return struct {
        const Self = @This();

        io: IO,
        dict_cap: ?usize,
        phase: Phase,
        header: Header,
        block_header: BlockHeader,
        block_start_total: u64,
        compressed_consumed: u64,
        compressed_limit: ?u64,
        reset_state: lzma2.ResetState,
        lzma: lzma.State,
        range: range.Decoder,
        chunk_data: []const u8,
        chunk_pos: usize,
        chunk_remaining: u32,
        blocks_hash: Sha256,
        blocks_size: u64,
        blocks_uncompressed: u64,
        blocks_list_size: u64,
        block_count: u64,
        index_size: u64,

        /// Build an engine over `io`, with the LZMA probability tables at
        /// `probs`. `dict_cap` is the Reader's `dict_len` (a Block declaring
        /// a larger dictionary fails `DictionaryTooLarge` before payload) or
        /// null for the one-shot decoder.
        pub fn init(io: IO, probs: *lzma.Probs, dict_cap: ?usize) Self {
            return .{
                .io = io,
                .dict_cap = dict_cap,
                .phase = .stream_header,
                .header = undefined,
                .block_header = undefined,
                .block_start_total = 0,
                .compressed_consumed = 0,
                .compressed_limit = null,
                .reset_state = .initial,
                .lzma = lzma.State.init(probs),
                .range = undefined,
                .chunk_data = &.{},
                .chunk_pos = 0,
                .chunk_remaining = 0,
                .blocks_hash = Sha256.init(.{}),
                .blocks_size = 0,
                .blocks_uncompressed = 0,
                .blocks_list_size = 0,
                .block_count = 0,
                .index_size = 0,
            };
        }

        /// Run the Stream until there are decoded bytes to return, the
        /// Stream ends cleanly (`error.EndOfStream` when nothing was added),
        /// or the host pauses with bytes already added.
        pub fn fill(self: *Self) Error!usize {
            const start_total = self.io.total();
            while (true) {
                switch (self.phase) {
                    .done => {
                        const added = self.io.total() - start_total;
                        if (added == 0) return error.EndOfStream;
                        return @intCast(added);
                    },
                    .stream_header => {
                        var bytes: [header_len]u8 = undefined;
                        try self.io.readExact(&bytes);
                        self.header = try parseStreamHeader(&bytes);
                        self.phase = .block_start;
                    },
                    .block_start => try self.blockStart(),
                    .lzma2_control => try self.lzma2Control(),
                    .lzma2_lzma => {
                        const status = try lzma2.decodeLzmaChunk(
                            IO,
                            &self.lzma,
                            &self.range,
                            &self.io,
                            &self.chunk_remaining,
                        );
                        if (status == .paused) return self.paused(start_total);
                        self.phase = .lzma2_control;
                    },
                    .lzma2_uncompressed => {
                        const status = try lzma2.copyUncompressedChunk(
                            IO,
                            &self.io,
                            self.chunk_data,
                            &self.chunk_pos,
                        );
                        if (status == .paused) return self.paused(start_total);
                        self.phase = .lzma2_control;
                    },
                    .block_padding => try self.blockPadding(),
                    .block_check => try self.blockCheck(),
                    .index => {
                        try self.readIndex();
                        self.phase = .footer;
                    },
                    .footer => {
                        var bytes: [footer_len]u8 = undefined;
                        try self.io.readExact(&bytes);
                        try checkFooter(&bytes, self.header, self.index_size);
                        self.phase = .done;
                    },
                }
                // Defer a Block's trailing metadata (padding, Check, Index,
                // Footer) when this fill added output, so a bad Check is
                // reported after the decoded bytes were served.
                if (self.phase == .block_padding and self.io.total() != start_total) {
                    return @intCast(self.io.total() - start_total);
                }
            }
        }

        /// No progress was possible: the serving region is too small for the
        /// next symbol or chunk (a contiguous consumer request near the
        /// buffer's capacity). A consumer can trigger it, so it is an error,
        /// not an assert.
        fn paused(self: *Self, start_total: u64) Error!usize {
            const added = self.io.total() - start_total;
            if (added == 0) return error.StreamTooLong;
            return @intCast(added);
        }

        /// `§3.1`: the Block Header if the next byte is `0x01..0xFF`, else
        /// the Index Indicator `0x00` (`§4.1`).
        fn blockStart(self: *Self) Error!void {
            const first = try self.io.readByte();
            if (first == 0x00) {
                self.phase = .index;
                return;
            }
            const block_header_len = (@as(usize, first) + 1) * 4;
            var header: [block_header_max]u8 = undefined;
            header[0] = first;
            try self.io.readExact(header[1..block_header_len]);
            const bh = try parseBlockHeader(
                header[0..block_header_len],
                self.header.check.size(),
            );
            if (self.dict_cap) |cap| {
                if (@as(u64, bh.dict_size) > @as(u64, cap)) {
                    return error.DictionaryTooLarge;
                }
            }
            self.block_header = bh;
            self.block_start_total = self.io.total();
            self.compressed_consumed = 0;
            self.compressed_limit = bh.compressed_size;
            self.lzma.dict_size = bh.dict_size;
            self.reset_state = .initial;
            self.chunk_data = &.{};
            self.chunk_pos = 0;
            self.chunk_remaining = 0;
            self.io.beginBlock(self.header.check);
            self.phase = .lzma2_control;
        }

        /// One LZMA2 control byte and its header: the reset state machine
        /// (`lzma2.classify`), the 21-bit/16-bit sizes, the properties byte,
        /// and the chunk payload staged through the host (`lzma2_decoder.c`
        /// `lzma2_decode`).
        fn lzma2Control(self: *Self) Error!void {
            const control = try self.readCompressedByte();
            const action = try lzma2.classify(self.reset_state, control);
            switch (action.kind) {
                .end => {
                    if (self.compressed_limit) |limit| {
                        if (self.compressed_consumed != limit) return error.WrongBlockSize;
                    }
                    self.phase = .block_padding;
                },
                .uncompressed => {
                    if (action.reset_dictionary) self.io.resetDictionary();
                    self.reset_state = action.next_state;
                    const b0 = try self.readCompressedByte();
                    const b1 = try self.readCompressedByte();
                    const size: u32 = ((@as(u32, b0) << 8) | @as(u32, b1)) + 1;
                    self.chunk_data = try self.takeChunk(size);
                    self.chunk_pos = 0;
                    self.phase = .lzma2_uncompressed;
                },
                .lzma => {
                    if (action.reset_dictionary) self.io.resetDictionary();
                    const b0 = try self.readCompressedByte();
                    const b1 = try self.readCompressedByte();
                    const size_bits: u32 = (@as(u32, control & 0x1f) << 16) |
                        (@as(u32, b0) << 8) | @as(u32, b1);
                    const unpacked: u32 = size_bits + 1;
                    const c0 = try self.readCompressedByte();
                    const c1 = try self.readCompressedByte();
                    const compressed: u32 = ((@as(u32, c0) << 8) | @as(u32, c1)) + 1;
                    if (action.read_properties) {
                        const props = try self.readCompressedByte();
                        try self.lzma.setProperties(props);
                    }
                    self.reset_state = action.next_state;
                    if (action.reset_state) self.lzma.resetState();
                    const data = try self.takeChunk(compressed);
                    self.range = range.Decoder.init(data) catch |err| switch (err) {
                        error.InvalidRangeCode => return error.InvalidRangeCode,
                        error.CompressedSizeMismatch => return error.CompressedSizeMismatch,
                    };
                    self.chunk_remaining = unpacked;
                    self.phase = .lzma2_lzma;
                },
            }
        }

        /// Read one byte of the Block's Compressed Data, bounded by the
        /// Header's Compressed Size when present (`§3.1.3`): reaching that
        /// size before the LZMA2 stream ends is `WrongBlockSize`.
        fn readCompressedByte(self: *Self) Error!u8 {
            if (self.compressed_limit) |limit| {
                if (self.compressed_consumed >= limit) return error.WrongBlockSize;
            }
            const byte = try self.io.readByte();
            self.compressed_consumed += 1;
            return byte;
        }

        /// Take `len` bytes of the Block's Compressed Data through the host,
        /// bounded by the declared Compressed Size when present.
        fn takeChunk(self: *Self, len: u32) Error![]const u8 {
            if (self.compressed_limit) |limit| {
                if (@as(u64, len) > limit - self.compressed_consumed) {
                    return error.WrongBlockSize;
                }
            }
            const data = try self.io.takeChunk(len);
            self.compressed_consumed += len;
            return data;
        }

        /// `§3.3`: 0..3 zero bytes making the Block a multiple of four bytes.
        fn blockPadding(self: *Self) Error!void {
            const content: u64 = @as(u64, self.block_header.header_len) +
                self.compressed_consumed;
            const pad: usize = @intCast((4 - content % 4) % 4);
            var i: usize = 0;
            while (i < pad) : (i += 1) {
                if (try self.io.readByte() != 0) return error.BadPadding;
            }
            self.phase = .block_check;
        }

        /// `§3.4`: read and verify the Block's Check, check the Block
        /// Header's Uncompressed Size when present (`§3.1.4`), and fold the
        /// real `(unpadded_size, uncompressed_size)` into the Stream's Index
        /// totals and hash.
        fn blockCheck(self: *Self) Error!void {
            const check_len = self.header.check.size();
            var stored: [32]u8 = undefined;
            try self.io.readExact(stored[0..check_len]);
            if (!self.io.checkMatches(stored[0..check_len])) return error.WrongChecksum;
            const block_out = self.io.total() - self.block_start_total;
            if (self.block_header.uncompressed_size) |declared| {
                if (block_out != declared) return error.WrongUncompressedSize;
            }
            const unpadded: u64 = @as(u64, self.block_header.header_len) +
                self.compressed_consumed + check_len;
            try self.appendBlockRecord(unpadded, block_out);
            self.phase = .block_start;
        }

        /// The Blocks-side Index accounting (`§4.2`, `§4.3`; liblzma
        /// `lzma_index_hash_append`): the record count, the sum of
        /// `ceil4(unpadded)` (the Blocks' total size including padding), the
        /// uncompressed sum, the record VLI sizes, and the SHA-256 pair hash.
        fn appendBlockRecord(self: *Self, unpadded: u64, uncompressed: u64) Error!void {
            if (unpadded < 5 or unpadded > max_unpadded) return error.BadIndex;
            if (uncompressed > max_vli) return error.BadIndex;
            const padded = (unpadded + 3) & ~@as(u64, 3);
            if (padded > max_vli - self.blocks_size) return error.BadIndex;
            self.blocks_size += padded;
            if (uncompressed > max_vli - self.blocks_uncompressed) return error.BadIndex;
            self.blocks_uncompressed += uncompressed;
            const list_add: u64 = @as(u64, vliSize(unpadded)) + vliSize(uncompressed);
            if (list_add > max_vli - self.blocks_list_size) return error.BadIndex;
            self.blocks_list_size += list_add;
            self.block_count += 1;
            hashPair(&self.blocks_hash, unpadded, uncompressed);
        }

        /// `§4`: the Index Indicator byte (0x00) was consumed by `blockStart`.
        /// Parse the Number of Records, each `(Unpadded Size, Uncompressed
        /// Size)` record, the zero Index Padding, and the CRC32, hashing the
        /// records the same way as the real Blocks; then compare the count,
        /// totals, and hashes (`IndexMismatch`) and enforce the 16 GiB Index
        /// and 2^63 - 1 Stream limits (`BadIndex`).
        fn readIndex(self: *Self) Error!void {
            var crc: u32 = crc32.crc32(0, &[_]u8{0x00});
            var index_len: u64 = 1;
            const count = try self.readIndexVli(&crc, &index_len);
            if (count != self.block_count) return error.IndexMismatch;
            var records_hash = Sha256.init(.{});
            var rec_size: u64 = 0;
            var rec_uncompressed: u64 = 0;
            var rec_list: u64 = 0;
            var record: u64 = 0;
            while (record < count) : (record += 1) {
                const before = index_len;
                const unpadded = try self.readIndexVli(&crc, &index_len);
                if (unpadded < 5 or unpadded > max_unpadded) return error.BadIndex;
                const uncompressed = try self.readIndexVli(&crc, &index_len);
                const padded = (unpadded + 3) & ~@as(u64, 3);
                if (padded > max_vli - rec_size) return error.BadIndex;
                rec_size += padded;
                if (uncompressed > max_vli - rec_uncompressed) return error.BadIndex;
                rec_uncompressed += uncompressed;
                const list_add = index_len - before;
                if (list_add > max_vli - rec_list) return error.BadIndex;
                rec_list += list_add;
                hashPair(&records_hash, unpadded, uncompressed);
            }
            const pad: usize = @intCast((4 - (index_len % 4)) % 4);
            var p: usize = 0;
            while (p < pad) : (p += 1) {
                const byte = try self.io.readByte();
                crc = crc32.crc32(crc, &[_]u8{byte});
                index_len += 1;
                if (byte != 0) return error.BadPadding;
            }
            var crc_bytes: [4]u8 = undefined;
            try self.io.readExact(&crc_bytes);
            index_len += 4;
            if (readInt(u32, &crc_bytes) != crc) return error.WrongIndexChecksum;
            if (rec_size != self.blocks_size or
                rec_uncompressed != self.blocks_uncompressed or
                rec_list != self.blocks_list_size)
            {
                return error.IndexMismatch;
            }
            var blocks_digest: [32]u8 = undefined;
            var blocks_hash = self.blocks_hash;
            blocks_hash.final(&blocks_digest);
            var records_digest: [32]u8 = undefined;
            records_hash.final(&records_digest);
            if (!mem.eql(u8, &blocks_digest, &records_digest)) return error.IndexMismatch;
            if (index_len > max_backward_size) return error.BadIndex;
            const stream_size = header_len + self.blocks_size + index_len + footer_len;
            if (stream_size > max_vli) return error.BadIndex;
            self.index_size = index_len;
        }

        /// One VLI in the Index, byte by byte, folding each byte into the
        /// Index CRC32 and length (`§1.2`).
        fn readIndexVli(self: *Self, crc: *u32, index_len: *u64) Error!u64 {
            var value: u64 = 0;
            var i: usize = 0;
            while (i < 9) : (i += 1) {
                const byte = try self.io.readByte();
                crc.* = crc32.crc32(crc.*, &[_]u8{byte});
                index_len.* += 1;
                value |= @as(u64, byte & 0x7f) << @intCast(7 * i);
                if (byte & 0x80 == 0) {
                    if (byte == 0 and i > 0) return error.BadVli;
                    return value;
                }
            }
            return error.BadVli;
        }
    };
}

// ---------------------------------------------------------------------------
// Tests. Spec: docs/specs/xz-file-format.txt §1.2 (VLIs), §2.1.1 (Stream
// Header), §2.1.2 (Stream Footer), §3.1 (Block Header), §4 (Index).
// ---------------------------------------------------------------------------

/// A little-endian u32 as bytes, for the header/footer CRC fields.
fn le32(value: u32) [4]u8 {
    var out: [4]u8 = undefined;
    writeInt(u32, &out, value);
    return out;
}

/// Build a Stream Header for `flags` with its computed CRC32.
fn makeHeader(flags: [2]u8) [header_len]u8 {
    var bytes: [header_len]u8 = undefined;
    bytes[0..6].* = header_magic;
    bytes[6..8].* = flags;
    bytes[8..12].* = le32(crc32.crc32(0, &flags));
    return bytes;
}

test "frame: the Stream Header checks, in CRC-first order" {
    // §2.1.1.1 — Magic Bytes; §2.1.1.3 — CRC32; §2.1.1.2 — Flags and Check ID.
    const good = makeHeader(.{ 0x00, 0x04 });
    const parsed = try parseStreamHeader(&good);
    try testing.expectEqual([2]u8{ 0x00, 0x04 }, parsed.flags);
    try testing.expectEqual(check.Kind.crc64, parsed.check);

    var bad = good;
    bad[0] = 0x00;
    try testing.expectError(error.BadMagic, parseStreamHeader(&bad));
    bad = good;
    bad[8] ^= 1;
    try testing.expectError(error.WrongStreamHeaderChecksum, parseStreamHeader(&bad));
    // First flags byte nonzero: BadStreamFlags (with a valid CRC).
    const first_nonzero = makeHeader(.{ 0x01, 0x00 });
    try testing.expectError(error.BadStreamFlags, parseStreamHeader(&first_nonzero));
    // Reserved high nibble: BadStreamFlags.
    const reserved = makeHeader(.{ 0x00, 0x10 });
    try testing.expectError(error.BadStreamFlags, parseStreamHeader(&reserved));
    // Reserved Check ID 0x02: UnsupportedCheck (its CRC is valid).
    const unsupported = makeHeader(.{ 0x00, 0x02 });
    try testing.expectError(error.UnsupportedCheck, parseStreamHeader(&unsupported));
    // A reserved Check ID whose CRC is wrong is a corrupt header first.
    var corrupt = unsupported;
    corrupt[8] ^= 1;
    try testing.expectError(error.WrongStreamHeaderChecksum, parseStreamHeader(&corrupt));
    // All four defined Check IDs parse.
    for ([_]struct { id: u8, kind: check.Kind }{
        .{ .id = 0x00, .kind = .none },
        .{ .id = 0x01, .kind = .crc32 },
        .{ .id = 0x04, .kind = .crc64 },
        .{ .id = 0x0a, .kind = .sha256 },
    }) |row| {
        const header = makeHeader(.{ 0x00, row.id });
        try testing.expectEqual(row.kind, (try parseStreamHeader(&header)).check);
    }
}

test "frame: the Stream Footer checks" {
    // §2.1.2.1 CRC32 over Backward Size + Flags; §2.1.2.2 Backward Size;
    // §2.1.2.3 Flags copy; §2.1.2.4 Magic last.
    const header = try parseStreamHeader(&makeHeader(.{ 0x00, 0x01 }));
    const index_size: u64 = 8;
    var footer: [footer_len]u8 = undefined;
    writeInt(u32, footer[4..8], @intCast(index_size / 4 - 1));
    footer[8] = 0x00;
    footer[9] = 0x01;
    footer[10] = 'Y';
    footer[11] = 'Z';
    footer[0..4].* = le32(crc32.crc32(0, footer[4..10]));
    try checkFooter(&footer, header, index_size);

    var bad = footer;
    bad[0] ^= 1;
    try testing.expectError(error.WrongStreamFooterChecksum, checkFooter(&bad, header, index_size));
    bad = footer;
    bad[9] = 0x04;
    bad[0..4].* = le32(crc32.crc32(0, bad[4..10]));
    try testing.expectError(error.WrongStreamFlags, checkFooter(&bad, header, index_size));
    bad = footer;
    writeInt(u32, bad[4..8], 0);
    bad[0..4].* = le32(crc32.crc32(0, bad[4..10]));
    try testing.expectError(error.BadBackwardSize, checkFooter(&bad, header, index_size));
    bad = footer;
    bad[11] = 'X';
    try testing.expectError(error.BadFooterMagic, checkFooter(&bad, header, index_size));
}

test "frame: a Block Header with both sizes parses, and its checks are specific" {
    // §3.1 — take the xz fixture good-1-block_header-1.xz's 20-byte Block
    // Header (both sizes present, four bytes of zero Header Padding). Its
    // fields: header size 0x03 -> 20 bytes, flags 0xC0, Compressed Size 17
    // (0x11), Uncompressed Size 13 (0x0D), LZMA2 filter 0x21 with props 0x0C
    // (256 KiB dictionary), padding 00 00 00 00, CRC32.
    const header = hex(
        "03c0110d21010800000000007fde39eb",
    );
    const bh = try parseBlockHeader(&header, 4);
    try testing.expectEqual(@as(usize, 16), bh.header_len);
    try testing.expectEqual(@as(?u64, 17), bh.compressed_size);
    try testing.expectEqual(@as(?u64, 13), bh.uncompressed_size);
    try testing.expectEqual(@as(u32, 64 * 1024), bh.dict_size);

    // Wrong CRC32 (§3.1.7).
    var bad = header;
    bad[header.len - 1] ^= 1;
    try testing.expectError(error.WrongBlockHeaderChecksum, parseBlockHeader(&bad, 4));
    // Reserved Block Flags bits (§3.1.2): flags 0x04, CRC recomputed.
    var reserved = header;
    reserved[1] |= 0x04;
    refreshHeaderCrc(&reserved);
    try testing.expectError(error.BadBlockHeader, parseBlockHeader(&reserved, 4));
    // Compressed Size zero (§3.1.3).
    const zero = hex("03c0000d2101080000000000a9345523");
    try testing.expectError(error.BadBlockHeader, parseBlockHeader(&zero, 4));
    // Compressed Size too big for the 63-bit Block bound (§3.1.3):
    // bad-1-block_header-4.xz's header (2^63 - 1).
    const huge = hex("0440ffffffffffffffff7f210108000063e23a70");
    try testing.expectError(error.BadBlockHeader, parseBlockHeader(&huge, 4));
    // Unsupported filter ID 0x7F (§3.1.5).
    const unknown_filter = hex("02007f0000000000006773dd");
    try testing.expectError(error.UnsupportedFilter, parseBlockHeader(&unknown_filter, 4));
    // Nonzero Header Padding (§3.1.6): byte 7 of content is 0x01.
    const padded = hex("02002101080000014e3f2464");
    try testing.expectError(error.BadPadding, parseBlockHeader(&padded, 4));
}

/// Recompute a test Block Header's trailing CRC32 after editing its content.
fn refreshHeaderCrc(header: []u8) void {
    const end = header.len - 4;
    header[end..][0..4].* = le32(crc32.crc32(0, header[0..end]));
}

fn hex(comptime text: []const u8) [text.len / 2]u8 {
    @setEvalBranchQuota(100_000);
    comptime assert(text.len % 2 == 0);
    var bytes: [text.len / 2]u8 = undefined;
    for (&bytes, 0..) |*byte, i| {
        byte.* = std.fmt.parseInt(u8, text[i * 2 ..][0..2], 16) catch unreachable;
    }
    return bytes;
}

test "frame: VLI decoding rejects non-minimal and overlong encodings" {
    // §1.2 — the spec's decode(): a multi-byte VLI whose last byte is 0x00
    // is invalid, and nine bytes is the maximum. The header helper maps a
    // truncated field to BadBlockHeader and a bad VLI to BadVli.
    const content_small = [_]u8{ 0x7f, 0x80, 0x01, 0x8d, 0x00, 0x80, 0x80 };
    var pos: usize = 0;
    try testing.expectEqual(@as(u64, 127), try parseBlockVli(&content_small, &pos));
    try testing.expectEqual(@as(u64, 128), try parseBlockVli(&content_small, &pos));
    try testing.expectError(error.BadVli, parseBlockVli(&content_small, &pos));
    // Ten-byte encoding: the ninth byte still has the high bit set.
    const ten = [_]u8{ 0x8d, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x01 };
    pos = 0;
    try testing.expectError(error.BadVli, parseBlockVli(&ten, &pos));
    // The widest valid VLI is nine bytes, 2^63 - 1.
    const widest = [_]u8{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x7f };
    pos = 0;
    try testing.expectEqual(max_vli, try parseBlockVli(&widest, &pos));
    try testing.expectEqual(@as(usize, 9), pos);
    // Running out of header bytes is BadBlockHeader (the field was cut off).
    const short = [_]u8{0x80};
    pos = 0;
    try testing.expectError(error.BadBlockHeader, parseBlockVli(&short, &pos));
}
