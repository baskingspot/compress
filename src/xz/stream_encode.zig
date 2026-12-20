//! The shared one-Stream `.xz` emitter: the Stream Header (§2.1.1), the
//! minimal 12-byte Block Header (§3.1), LZMA2 chunks through
//! `lzma2_encode.zig`, Block Padding (§3.3), the Block Check (§3.4), the
//! single-record Index (§4), and the Stream Footer (§2.1.2). Empty input
//! takes the zero-Block Stream path (Header, empty Index, Footer), byte for
//! byte what the xz CLI and Python write for the selected Check.
//!
//! Both the one-shot `encode.zig` and the streaming `Writer.zig` drive this
//! type, so the container is written in one place. It writes only through a
//! caller-owned `*Io.Writer` (the one-shot fixes that over `target`), and
//! its state lives in slices of the caller's `Buffer(dict_len)`.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const testing = std.testing;

const fastmem = @import("fastmem");

const internal = @import("../internal/root.zig");
const crc32 = internal.crc32;
const check = @import("check.zig");
const frame = @import("frame.zig");
const lzma = @import("lzma.zig");
const lzma2_encode = @import("lzma2_encode.zig");
const match_encode = @import("match_encode.zig");

/// The caller-owned encoder workspace for a dictionary capacity of
/// `dict_len` bytes: the sliding window plus the 64 KiB chunk staging
/// region, one 32-bit chain link per dictionary byte, the hash head table,
/// the 64 KiB compressed-chunk staging region, and the LZMA probability
/// tables. `encode.Buffer(dict_len)` and `Writer.Buffer(dict_len)` are this
/// type; `dict_len` must be at least 4096.
pub fn Buffer(comptime dict_len: usize) type {
    comptime assert(dict_len >= 4096);
    return struct {
        window: [dict_len + lzma2_encode.max_chunk]u8 = undefined,
        prev: [dict_len]u32 = undefined,
        head: [match_encode.hashEntries(dict_len)]u32 = undefined,
        chunk_out: [lzma2_encode.max_chunk]u8 = undefined,
        probs: lzma.Probs = undefined,
    };
}

/// One level's encoder tuning: the LZMA2 dictionary size and property code
/// and the hash-chain finder's `nice_len` and search depth.
pub const Params = struct {
    dict_size: u32,
    dict_code: u8,
    nice_len: u32,
    depth: u32,
};

/// The level table shared by the one-shot and streaming entry points. The
/// tags are the CLI fast-mode preset numbers (`Level` in `encode.zig`).
pub fn paramsForLevel(level: u8) Params {
    return switch (level) {
        0 => .{ .dict_size = 256 * 1024, .dict_code = 12, .nice_len = 128, .depth = 4 },
        1 => .{ .dict_size = 1024 * 1024, .dict_code = 16, .nice_len = 128, .depth = 8 },
        2 => .{ .dict_size = 2 * 1024 * 1024, .dict_code = 18, .nice_len = 273, .depth = 24 },
        3 => .{ .dict_size = 4 * 1024 * 1024, .dict_code = 20, .nice_len = 273, .depth = 48 },
        else => unreachable,
    };
}

/// Little-endian u32 into a slice (`§1.1`: fixed multibyte integers are
/// little-endian).
fn putLe32(dest: []u8, value: u32) void {
    assert(dest.len >= 4);
    dest[0] = @truncate(value);
    dest[1] = @truncate(value >> 8);
    dest[2] = @truncate(value >> 16);
    dest[3] = @truncate(value >> 24);
}

/// The minimal encoding of `value` as a VLI (`§1.2`): 1..9 bytes, 7 bits
/// per byte, high bit set on every byte but the last. Returns the length.
fn encodeVli(value: u64, out: *[9]u8) usize {
    assert(value <= frame.max_vli);
    var v = value;
    var n: usize = 0;
    while (true) {
        const byte: u8 = @intCast(v & 0x7f);
        v >>= 7;
        if (v == 0) {
            out[n] = byte;
            n += 1;
            return n;
        }
        out[n] = byte | 0x80;
        n += 1;
    }
}

/// The 12-byte Stream Header (`§2.1.1`): Magic Bytes, Stream Flags (byte 0
/// null, Check ID in byte 1's low nibble), and the CRC32 over the flags.
fn makeStreamHeader(kind: check.Kind) [frame.header_len]u8 {
    var bytes: [frame.header_len]u8 = undefined;
    bytes[0..6].* = frame.header_magic;
    const flags = [2]u8{ 0x00, kind.id() };
    bytes[6..8].* = flags;
    putLe32(bytes[8..12], crc32.crc32(0, &flags));
    return bytes;
}

/// The minimal 12-byte Block Header (`§3.1`): size byte 0x02, flags 0x00
/// (one filter, no optional sizes), Filter ID 0x21 (LZMA2), properties size
/// 1, the dictionary property byte, three zero padding bytes, and the CRC32
/// over the first eight bytes.
fn makeBlockHeader(dict_code: u8) [12]u8 {
    var bytes: [12]u8 = .{
        0x02, 0x00, 0x21, 0x01, dict_code, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
    };
    putLe32(bytes[8..12], crc32.crc32(0, bytes[0..8]));
    return bytes;
}

/// The 12-byte Stream Footer (`§2.1.2`): CRC32 over Backward Size + Stream
/// Flags, Backward Size (`index_size / 4 - 1`), the flags copy, and "YZ".
fn writeFooter(dest: *[frame.footer_len]u8, kind: check.Kind, index_size: u64) void {
    assert(index_size % 4 == 0);
    assert(index_size >= 4);
    const backward = index_size / 4 - 1;
    assert(backward <= std.math.maxInt(u32));
    putLe32(dest[4..8], @intCast(backward));
    dest[8] = 0x00;
    dest[9] = kind.id();
    dest[10] = frame.footer_magic[0];
    dest[11] = frame.footer_magic[1];
    putLe32(dest[0..4], crc32.crc32(0, dest[4..10]));
}

/// The Stream emitter over one caller-owned `Io.Writer`.
pub const StreamWriter = struct {
    output: *Io.Writer,
    params: Params,
    check_kind: check.Kind,
    check_state: check.State,
    lzma2: lzma2_encode.StreamState,
    finder: match_encode.HashChain,
    chunk_out: []u8,
    header_written: bool,
    block_started: bool,
    /// Input bytes written into the Block so far (its absolute output
    /// position).
    total_input: u64,
    /// LZMA2 compressed-data bytes written so far, chunks only until
    /// `finish` adds the end marker.
    lzma2_len: u64,

    /// Bind the emitter to `output` and the caller's `Buffer(dict_len)`,
    /// resetting the probability tables and the match-finder tables.
    pub fn init(
        comptime dict_len: usize,
        output: *Io.Writer,
        buffer: *Buffer(dict_len),
        params: Params,
        check_kind: check.Kind,
    ) StreamWriter {
        const hash_bits = match_encode.hashBits(dict_len);
        var finder: match_encode.HashChain = .init(buffer.head[0..], buffer.prev[0..], hash_bits, .{
            .dict_size = params.dict_size,
            .depth = params.depth,
            .nice_len = params.nice_len,
        });
        finder.reset();
        return .{
            .output = output,
            .params = params,
            .check_kind = check_kind,
            .check_state = check.State.init(check_kind),
            .lzma2 = lzma2_encode.StreamState.init(&buffer.probs, params.dict_size),
            .finder = finder,
            .chunk_out = buffer.chunk_out[0..],
            .header_written = false,
            .block_started = false,
            .total_input = 0,
            .lzma2_len = 0,
        };
    }

    /// Encode one non-empty chunk of at most 64 KiB. `chunk` is the input
    /// slice; `window` is the contiguous match-finder view covering the
    /// retained history plus this chunk and ending at the chunk's last byte
    /// (its tail must be `chunk`'s bytes); `base` is the absolute stream
    /// position of `window[0]`. Writes the Stream and Block Headers first if
    /// this is the first chunk.
    pub fn writeChunk(
        self: *StreamWriter,
        chunk: []const u8,
        window: []const u8,
        base: u64,
    ) Io.Writer.Error!void {
        assert(chunk.len >= 1);
        assert(chunk.len <= lzma2_encode.max_chunk);
        assert(base <= self.total_input);
        const chunk_len_u64: u64 = @intCast(chunk.len);
        assert(base + @as(u64, @intCast(window.len)) == self.total_input + chunk_len_u64);
        if (!self.header_written) try self.writeHeaders();
        self.finder.setWindow(window, base);
        const encoded = self.lzma2.encodeChunk(
            &self.finder,
            chunk,
            self.total_input,
            self.chunk_out,
        );
        try self.output.writeAll(encoded.header[0..encoded.header_len]);
        try self.output.writeAll(encoded.payload);
        self.check_state.update(chunk);
        self.total_input += chunk_len_u64;
        self.lzma2_len += @as(u64, encoded.header_len) + @as(u64, @intCast(encoded.payload.len));
        self.block_started = true;
    }

    fn writeHeaders(self: *StreamWriter) Io.Writer.Error!void {
        var bytes: [frame.header_len + 12]u8 = undefined;
        bytes[0..frame.header_len].* = makeStreamHeader(self.check_kind);
        bytes[frame.header_len..][0..12].* = makeBlockHeader(self.params.dict_code);
        try self.output.writeAll(&bytes);
        self.header_written = true;
    }

    /// Finish the Stream: with no input, write the 32-byte zero-Block
    /// Stream; otherwise write the LZMA2 end marker, Block Padding, the
    /// Check field, the Index, and the Footer. The caller flushes `output`.
    pub fn finish(self: *StreamWriter) Io.Writer.Error!void {
        if (!self.block_started) {
            try self.writeEmptyStream();
            return;
        }
        // The LZMA2 end marker (`lzma2_encoder.c`), then 0..3 zero padding
        // bytes so header + compressed data rounds to a multiple of four
        // (§3.3; every Check size is already a multiple of four).
        self.lzma2_len += 1;
        const content: u64 = 12 + self.lzma2_len;
        const pad: usize = @intCast((4 - content % 4) % 4);
        const tail = [4]u8{ lzma2_encode.end_marker, 0x00, 0x00, 0x00 };
        try self.output.writeAll(tail[0 .. 1 + pad]);
        var field: [32]u8 = undefined;
        self.check_state.writeField(&field);
        const check_len = self.check_kind.size();
        if (check_len > 0) try self.output.writeAll(field[0..check_len]);
        const unpadded: u64 = 12 + self.lzma2_len + @as(u64, @intCast(check_len));
        try self.writeIndexAndFooter(unpadded);
    }

    fn writeEmptyStream(self: *StreamWriter) Io.Writer.Error!void {
        var bytes: [frame.header_len + 8 + frame.footer_len]u8 = undefined;
        bytes[0..frame.header_len].* = makeStreamHeader(self.check_kind);
        // Empty Index: indicator 0x00, zero records 0x00, two padding
        // zeros, CRC32 over those four bytes (§4).
        const idx = [4]u8{ 0x00, 0x00, 0x00, 0x00 };
        bytes[frame.header_len..][0..4].* = idx;
        putLe32(bytes[frame.header_len + 4 ..][0..4], crc32.crc32(0, &idx));
        var footer: [frame.footer_len]u8 = undefined;
        writeFooter(&footer, self.check_kind, 8);
        const footer_at = frame.header_len + 8;
        bytes[footer_at..][0..frame.footer_len].* = footer;
        try self.output.writeAll(&bytes);
    }

    fn writeIndexAndFooter(self: *StreamWriter, unpadded: u64) Io.Writer.Error!void {
        assert(unpadded <= frame.max_unpadded);
        assert(self.total_input <= frame.max_vli);
        var buf: [24]u8 = undefined;
        buf[0] = 0x00; // Index Indicator
        buf[1] = 0x01; // Number of Records: one
        var pos: usize = 2;
        var vli: [9]u8 = undefined;
        var n = encodeVli(unpadded, &vli);
        fastmem.copy(u8, buf[pos..][0..n], vli[0..n]);
        pos += n;
        n = encodeVli(self.total_input, &vli);
        fastmem.copy(u8, buf[pos..][0..n], vli[0..n]);
        pos += n;
        const index_pad = (4 - pos % 4) % 4;
        if (index_pad > 0) fastmem.set(u8, buf[pos..][0..index_pad], 0);
        pos += index_pad;
        const index_crc = crc32.crc32(0, buf[0..pos]);
        buf[pos] = @truncate(index_crc);
        buf[pos + 1] = @truncate(index_crc >> 8);
        buf[pos + 2] = @truncate(index_crc >> 16);
        buf[pos + 3] = @truncate(index_crc >> 24);
        pos += 4;
        try self.output.writeAll(buf[0..pos]);
        var footer: [frame.footer_len]u8 = undefined;
        writeFooter(&footer, self.check_kind, @intCast(pos));
        try self.output.writeAll(&footer);
    }
};

// ---------------------------------------------------------------------------
// Tests. Spec: xz-file-format.txt §1.1, §1.2, §2.1.1, §2.1.2, §3.1, §3.3,
// §3.4, §4, §5.3.1. The full Stream round-trips live in encode.zig; these
// pin the header/VLI/empty-Stream primitives.
// ---------------------------------------------------------------------------

test "stream_encode: VLI encoding is minimal and covers the 63-bit range" {
    // §1.2: 7 bits per byte, little-endian groups, high bit on all but the
    // last byte; 0 is one byte; 2^63 - 1 is nine bytes.
    var out: [9]u8 = undefined;
    try testing.expectEqual(@as(usize, 1), encodeVli(0, &out));
    try testing.expectEqual(@as(u8, 0x00), out[0]);
    try testing.expectEqual(@as(usize, 1), encodeVli(127, &out));
    try testing.expectEqual(@as(u8, 0x7f), out[0]);
    try testing.expectEqual(@as(usize, 2), encodeVli(128, &out));
    try testing.expectEqual(@as(u8, 0x80), out[0]);
    try testing.expectEqual(@as(u8, 0x01), out[1]);
    try testing.expectEqual(@as(usize, 9), encodeVli(frame.max_vli, &out));
    try testing.expectEqual(@as(u8, 0x7f), out[8]);
    try testing.expectEqual(@as(u8, 0xff), out[0]);
}

test "stream_encode: the empty Streams match the xz CLI and Python bytes" {
    // xz-file-format.txt §2.1 — the 32-byte zero-Block Stream for each
    // Check; the golden empty streams are the xz CLI's and Python's bytes.
    const golden = @import("golden.zig");
    const kinds = [_]check.Kind{ .none, .crc32, .crc64, .sha256 };
    for (kinds, 0..) |kind, i| {
        var target: [40]u8 = undefined;
        var out: Io.Writer = .fixed(&target);
        var ws: Buffer(4096) = undefined;
        const params: Params = .{ .dict_size = 4096, .dict_code = 0, .nice_len = 128, .depth = 4 };
        var sw: StreamWriter = .init(4096, &out, &ws, params, kind);
        try sw.finish();
        try testing.expectEqual(golden.empty_streams[i].source.len, out.end);
        try testing.expectEqualSlices(u8, golden.empty_streams[i].source, target[0..out.end]);
    }
}
