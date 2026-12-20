//! The encoder half of the LZMA2 chunk layer. The chunk wire format is not
//! in the vendored xz specification (§3.2 leaves filter-specific data out of
//! scope); the authority is liblzma 5.8.4 `src/liblzma/lzma/lzma2_encoder.c`
//! (`lzma2_header_lzma`, `lzma2_header_uncompressed`) and
//! `lzma2_decoder.c` (`lzma2_decode`), with the dictionary property in
//! `xz-file-format.txt §5.3.1` and the `lc + lp <= 4` limit in
//! `lzma-specification.txt` ("The new scheme to encode LZMA properties").
//!
//! Each chunk holds at most 64 KiB of uncompressed input (`max_chunk`), so
//! the 16-bit compressed-size field can never overflow and a chunk is
//! emitted as an LZMA chunk only when its range-coded payload is smaller
//! than the uncompressed chunk. Otherwise the chunk is emitted raw
//! (uncompressed), with the dictionary-reset control `0x01` for the first
//! chunk and `0x02` after it.
//!
//! The reset modes mirror the decoder's state machine (`lzma2.ResetState`):
//! the first LZMA chunk is mode 3 (`0xE0`: dictionary reset, state reset,
//! properties); after an uncompressed chunk the next LZMA chunk is mode 2
//! (`0xC0`) if no LZMA chunk has supplied properties yet, else mode 1
//! (`0xA0`, state reset without properties); consecutive LZMA chunks
//! continue with mode 0 (`0x80`). The chunk stream ends with the `0x00` end
//! marker; no LZMA end-of-payload marker is ever emitted.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const fastmem = @import("fastmem");

const repeat = @import("../repeat.zig");
const lzma = @import("lzma.zig");
const lzma_encode = @import("lzma_encode.zig");
const match_encode = @import("match_encode.zig");
const range_enc = @import("range_encode.zig");

/// The largest uncompressed chunk this encoder emits: 64 KiB, so the
/// compressed-size field (`0xFFFF + 1` = 64 KiB) bounds a chunk and the raw
/// fallback covers every chunk that does not shrink.
pub const max_chunk: usize = 65536;

/// The LZMA properties byte for `lc = 3, lp = 0, pb = 2` (all levels):
/// `(pb * 5 + lp) * 9 + lc = 0x5D`.
pub const props_byte: u8 = 0x5d;

/// The properties the encoder's model uses at every level.
pub const properties: lzma.Properties = .{ .lc = 3, .lp = 0, .pb = 2 };

/// The LZMA2 stream's end-of-payload marker.
pub const end_marker: u8 = 0x00;

/// One encoded chunk: the control/size/properties header (3 to 6 bytes) and
/// the payload slice (the range-coded chunk or the raw chunk bytes).
pub const EncodedChunk = struct {
    header: [6]u8,
    header_len: u8,
    payload: []const u8,
    is_lzma: bool,
};

/// The LZMA2 chunk state across one Block: the LZMA model state and the
/// encoder-side reset flags matching the decoder's
/// (`lzma2.ResetState`).
pub const StreamState = struct {
    model: lzma_encode.State,
    /// A chunk has reset the dictionary (the first chunk always does).
    dict_reset_done: bool,
    /// An LZMA chunk has carried the properties byte.
    props_sent: bool,
    /// The next LZMA chunk must reset the LZMA state (after an uncompressed
    /// chunk or before the first LZMA chunk).
    need_state_reset: bool,

    pub fn init(probs: *lzma.Probs, dict_size: u32) StreamState {
        var state: StreamState = .{
            .model = lzma_encode.State.init(probs),
            .dict_reset_done = false,
            .props_sent = false,
            .need_state_reset = true,
        };
        state.model.setProperties(properties);
        state.model.dict_size = dict_size;
        state.model.resetState();
        return state;
    }

    /// Encode one non-empty chunk of at most `max_chunk` bytes. `chunk` is
    /// the input chunk's bytes; `chunk_start` is its absolute output
    /// position in the Block; the finder's window covers the history plus
    /// this chunk (`finder.end == chunk_start + chunk.len`). `chunk_out`
    /// must hold at least `chunk.len` bytes: the range encoder is bounded to
    /// `chunk.len`, so filling it is the compressed-not-smaller signal.
    ///
    /// On either return path the finder has prepared all chunk positions
    /// (through `prepare(chunk_start + chunk.len)`) for the next chunk, and
    /// the caller writes `header[0..header_len]` then `payload` in order.
    pub fn encodeChunk(
        self: *StreamState,
        finder: *match_encode.HashChain,
        chunk: []const u8,
        chunk_start: u64,
        chunk_out: []u8,
    ) EncodedChunk {
        assert(chunk.len >= 1);
        assert(chunk.len <= max_chunk);
        assert(chunk_out.len >= chunk.len);
        const chunk_end = chunk_start + @as(u64, @intCast(chunk.len));
        assert(finder.end == chunk_end);
        // The reset mode this chunk would use as an LZMA chunk:
        // 3 = dict reset + state reset + props, 2 = state reset + props,
        // 1 = state reset, 0 = continue.
        const mode: u8 = if (!self.dict_reset_done)
            3
        else if (!self.props_sent)
            2
        else if (self.need_state_reset)
            1
        else
            0;
        if (mode != 0) self.model.resetState();
        var enc: range_enc.Encoder = .init(chunk_out[0..chunk.len]);
        const status = lzma_encode.encodeChunk(
            &self.model,
            finder,
            chunk_start,
            @intCast(chunk.len),
            &enc,
        );
        const compressed = status == .complete and !enc.overflow and enc.pos < chunk.len;
        if (compressed) {
            const csz = enc.pos;
            assert(csz >= 1);
            assert(csz <= chunk.len);
            const usz1: u32 = @intCast(chunk.len - 1);
            const csz1: u32 = @intCast(csz - 1);
            var header: [6]u8 = undefined;
            header[0] = 0x80 | (mode << 5) | @as(u8, @truncate(usz1 >> 16));
            header[1] = @truncate(usz1 >> 8);
            header[2] = @truncate(usz1);
            header[3] = @truncate(csz1 >> 8);
            header[4] = @truncate(csz1);
            var header_len: u8 = 5;
            if (mode >= 2) {
                header[5] = props_byte;
                header_len = 6;
            }
            self.dict_reset_done = true;
            self.props_sent = true;
            self.need_state_reset = false;
            return .{
                .header = header,
                .header_len = header_len,
                .payload = chunk_out[0..csz],
                .is_lzma = true,
            };
        }
        // Fall back to an uncompressed chunk: the partial range stream is
        // discarded, and the next LZMA chunk must reset the LZMA state
        // (which also discards the mutated probabilities and reps).
        finder.prepare(chunk_end);
        const control: u8 = if (!self.dict_reset_done) 0x01 else 0x02;
        const usz1: u32 = @intCast(chunk.len - 1);
        var header: [6]u8 = .{ 0, 0, 0, 0, 0, 0 };
        header[0] = control;
        header[1] = @truncate(usz1 >> 8);
        header[2] = @truncate(usz1);
        self.dict_reset_done = true;
        self.need_state_reset = true;
        return .{
            .header = header,
            .header_len = 3,
            .payload = chunk,
            .is_lzma = false,
        };
    }
};

// ---------------------------------------------------------------------------
// Tests. Spec: xz-file-format.txt §5.3.1 (the dictionary property);
// lzma-specification.txt "The new scheme to encode LZMA properties";
// liblzma 5.8.4 lzma2_encoder.c/lzma2_decoder.c (chunk control bytes and
// reset modes). These pin the emitted headers and mode progression; the
// full Stream round-trips through our decoder live in encode.zig.
// ---------------------------------------------------------------------------

const TestWorkspace = struct {
    head: []u32,
    prev: []u32,
    chunk_out: []u8,
    probs: lzma.Probs,
};

fn testWorkspace(gpa: Allocator, dict_len: usize) !TestWorkspace {
    const hash_bits = match_encode.hashBits(65_536);
    const head = try gpa.alloc(u32, @as(usize, 1) << hash_bits);
    const prev = try gpa.alloc(u32, dict_len);
    const chunk_out = try gpa.alloc(u8, max_chunk);
    return .{
        .head = head,
        .prev = prev,
        .chunk_out = chunk_out,
        .probs = undefined,
    };
}

fn testRelease(gpa: Allocator, ws: TestWorkspace) void {
    gpa.free(ws.head);
    gpa.free(ws.prev);
    gpa.free(ws.chunk_out);
}

fn testFinder(ws: *TestWorkspace, dict_size: u32) match_encode.HashChain {
    const hash_bits = match_encode.hashBits(65_536);
    var finder: match_encode.HashChain = .init(ws.head, ws.prev, hash_bits, .{
        .dict_size = dict_size,
        .depth = 8,
        .nice_len = 128,
    });
    finder.reset();
    return finder;
}

test "lzma2_encode: the first compressible chunk is mode 3 and follows the chunk header layout" {
    // liblzma lzma2_encoder.c lzma2_header_lzma: control 0xE0 for the first
    // chunk (dictionary reset + state reset + properties), usz-1 (21 bits),
    // csz-1 (16 bits), then the properties byte 0x5D (lc=3, lp=0, pb=2).
    const gpa = testing.allocator;
    var ws = try testWorkspace(gpa, 65_536);
    defer testRelease(gpa, ws);
    var state: StreamState = .init(&ws.probs, 65_536);
    var finder = testFinder(&ws, 65_536);
    const text = repeat.repeatString("the quick brown fox jumps over the lazy dog. ", 20);
    finder.setWindow(text, 0);
    const chunk = state.encodeChunk(&finder, text, 0, ws.chunk_out);
    try testing.expect(chunk.is_lzma);
    try testing.expectEqual(@as(u8, 6), chunk.header_len);
    try testing.expectEqual(@as(u8, 0xe0), chunk.header[0]);
    // 900 - 1 = 899 = 0x0383, split into the 21-bit field's two bytes.
    try testing.expectEqual(@as(u8, 0x03), chunk.header[1]);
    try testing.expectEqual(@as(u8, 0x83), chunk.header[2]);
    const csz: usize = (@as(usize, chunk.header[3]) << 8 | chunk.header[4]) + 1;
    try testing.expectEqual(chunk.payload.len, csz);
    try testing.expectEqual(@as(u8, props_byte), chunk.header[5]);
    try testing.expect(state.dict_reset_done);
    try testing.expect(state.props_sent);
    try testing.expect(!state.need_state_reset);
}

test "lzma2_encode: incompressible chunks fall back to raw with 0x01 then 0x02" {
    // liblzma lzma2_encoder.c lzma2_header_uncompressed: control 0x01
    // (dictionary reset) for the first chunk, 0x02 after it; the size is
    // big-endian size - 1 and the payload is the raw input.
    const gpa = testing.allocator;
    var ws = try testWorkspace(gpa, 65_536);
    defer testRelease(gpa, ws);
    var state: StreamState = .init(&ws.probs, 65_536);
    var finder = testFinder(&ws, 65_536);
    const random = [_]u8{ 0x9a, 0x17, 0xf2, 0x44 };
    finder.setWindow(&random, 0);
    const first = state.encodeChunk(&finder, &random, 0, ws.chunk_out);
    try testing.expect(!first.is_lzma);
    try testing.expectEqual(@as(u8, 3), first.header_len);
    try testing.expectEqual(@as(u8, 0x01), first.header[0]);
    try testing.expectEqual(@as(u8, 0x00), first.header[1]);
    try testing.expectEqual(@as(u8, random.len - 1), first.header[2]);
    try testing.expectEqualSlices(u8, &random, first.payload);
    try testing.expect(state.dict_reset_done);
    try testing.expect(!state.props_sent);
    try testing.expect(state.need_state_reset);

    // A second raw chunk: no dictionary reset, control 0x02.
    var combined: [8]u8 = undefined;
    fastmem.copy(u8, combined[0..4], &random);
    fastmem.copy(u8, combined[4..8], &random);
    finder.setWindow(&combined, 0);
    const second = state.encodeChunk(&finder, combined[4..8], 4, ws.chunk_out);
    try testing.expect(!second.is_lzma);
    try testing.expectEqual(@as(u8, 0x02), second.header[0]);
    try testing.expectEqualSlices(u8, &random, second.payload);
}

test "lzma2_encode: reset modes follow raw and LZMA chunks" {
    // Compressible first chunk -> 0xE0; following compressible -> 0x80;
    // raw fallback -> 0x02; next LZMA resets state -> 0xA0 (no props). A raw
    // first chunk -> 0x01; next LZMA -> 0xC0 (state reset + props, no
    // dictionary reset).
    const gpa = testing.allocator;
    var ws = try testWorkspace(gpa, 65_536);
    defer testRelease(gpa, ws);
    const text = repeat.repeatString("the quick brown fox jumps over the lazy dog. ", 20);
    const noise = [_]u8{ 0x9a, 0x17, 0xf2, 0x44 };
    const total = text.len * 2 + noise.len + text.len;
    const combined = try gpa.alloc(u8, total);
    defer gpa.free(combined);
    fastmem.copy(u8, combined[0..text.len], text);
    fastmem.copy(u8, combined[text.len .. text.len * 2], text);
    fastmem.copy(u8, combined[text.len * 2 ..][0..noise.len], &noise);
    fastmem.copy(u8, combined[text.len * 2 + noise.len ..][0..text.len], text);

    var state: StreamState = .init(&ws.probs, 65_536);
    var finder = testFinder(&ws, 65_536);
    finder.setWindow(combined[0..text.len], 0);
    const c1 = state.encodeChunk(&finder, combined[0..text.len], 0, ws.chunk_out);
    try testing.expect(c1.is_lzma);
    try testing.expectEqual(@as(u8, 0xe0), c1.header[0] & 0xe0);

    finder.setWindow(combined[0 .. text.len * 2], 0);
    const c2 = state.encodeChunk(
        &finder,
        combined[text.len .. text.len * 2],
        text.len,
        ws.chunk_out,
    );
    try testing.expect(c2.is_lzma);
    try testing.expectEqual(@as(u8, 0x80), c2.header[0] & 0xe0);

    const raw_offset = text.len * 2;
    finder.setWindow(combined[0 .. raw_offset + noise.len], 0);
    const raw = state.encodeChunk(
        &finder,
        combined[raw_offset..][0..noise.len],
        raw_offset,
        ws.chunk_out,
    );
    try testing.expect(!raw.is_lzma);
    try testing.expectEqual(@as(u8, 0x02), raw.header[0]);

    const after_raw = raw_offset + noise.len;
    finder.setWindow(combined[0 .. after_raw + text.len], 0);
    const c3 = state.encodeChunk(
        &finder,
        combined[after_raw..][0..text.len],
        after_raw,
        ws.chunk_out,
    );
    try testing.expect(c3.is_lzma);
    try testing.expectEqual(@as(u8, 0xa0), c3.header[0] & 0xe0);
    try testing.expectEqual(@as(u8, 5), c3.header_len);

    // A stream whose first chunk is raw, then LZMA: mode 2 (0xC0 + props,
    // no dictionary reset).
    const tail_total = noise.len + text.len;
    const tail_combined = try gpa.alloc(u8, tail_total);
    defer gpa.free(tail_combined);
    fastmem.copy(u8, tail_combined[0..noise.len], &noise);
    fastmem.copy(u8, tail_combined[noise.len..], text);
    var state2: StreamState = .init(&ws.probs, 65_536);
    var finder2 = testFinder(&ws, 65_536);
    finder2.setWindow(tail_combined[0..noise.len], 0);
    const r1 = state2.encodeChunk(&finder2, tail_combined[0..noise.len], 0, ws.chunk_out);
    try testing.expect(!r1.is_lzma);
    try testing.expectEqual(@as(u8, 0x01), r1.header[0]);
    finder2.setWindow(tail_combined, 0);
    const c4 = state2.encodeChunk(
        &finder2,
        tail_combined[noise.len..],
        noise.len,
        ws.chunk_out,
    );
    try testing.expect(c4.is_lzma);
    try testing.expectEqual(@as(u8, 0xc0), c4.header[0] & 0xe0);
    try testing.expectEqual(@as(u8, 6), c4.header_len);
    try testing.expectEqual(@as(u8, props_byte), c4.header[5]);
}
