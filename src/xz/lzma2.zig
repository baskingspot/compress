//! The LZMA2 chunk layer: the filter property's dictionary size, the chunk
//! control/reset state machine, and the per-chunk decode loops (an LZMA chunk
//! through the LZMA1 core, an uncompressed chunk as a raw copy).
//!
//! The chunk wire format is not in the vendored xz specification (§3.2 leaves
//! filter-specific data out of scope); the authority is liblzma 5.8.4
//! `src/liblzma/lzma/lzma2_decoder.c` (`lzma2_decode`,
//! `lzma_lzma2_props_decode`) and `src/liblzma/lzma/lzma_decoder.c`
//! (`lzma_decode`, `lzma_decoder_reset`), with the filter property's
//! dictionary formula in `xz-file-format.txt` §5.3.1 and the `lc + lp <= 4`
//! limit in `lzma-specification.txt` ("The new scheme to encode LZMA
//! properties"). The state machine here is the decoder's: the first chunk
//! resets the dictionary, a dictionary reset forces the next LZMA chunk to
//! carry properties, and state-only resets keep them.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const fastmem = @import("fastmem");

const repeat = @import("../repeat.zig");
const lzma = @import("lzma.zig");
const range = @import("range.zig");

/// The largest uncompressed chunk: 2 MiB (`control & 0x1F` plus two more
/// bytes, plus one).
pub const max_uncompressed: u32 = 2 * 1024 * 1024;
/// The largest compressed chunk: 64 KiB (`0xFFFF + 1`).
pub const max_compressed: u32 = 65536;
/// The real match length bound the pause check reserves room for.
pub const max_match_len: u32 = lzma.match_len_max;

pub const Error = error{
    BadFilterProperties,
    BadLzma2Control,
    BadLzma2Reset,
    BadLzmaProperties,
    CompressedSizeMismatch,
    CorruptInput,
    BadMatchDistance,
    UnexpectedEopm,
    DecompressedSizeMismatch,
    BufferTooSmall,
};

/// Decode the LZMA2 filter property byte (`xz-file-format.txt` §5.3.1):
/// bits 0-5 are the dictionary code 0..40, bits 6-7 are reserved zeros; code
/// 40 is 4 GiB - 1, the others are `(2 | (code & 1)) << (code / 2 + 11)`.
/// Reserved bits or a code above 40 are `BadFilterProperties` (liblzma
/// `lzma_lzma2_props_decode` rejects both).
pub fn dictionarySize(props: u8) error{BadFilterProperties}!u32 {
    if (props & 0xc0 != 0) return error.BadFilterProperties;
    const code: u32 = props & 0x3f;
    if (code > 40) return error.BadFilterProperties;
    if (code == 40) return 0xffff_ffff;
    const mantissa: u32 = 2 | (code & 1);
    return mantissa << @intCast(code / 2 + 11);
}

/// The chunk reset state, the decoder's two liblzma flags
/// (`need_properties`, `need_dictionary_reset`) folded into one enum:
///
/// - `initial`: no chunk has reset the dictionary yet; the first chunk must
///   reset it (`0x01` or an LZMA chunk `>= 0xE0`). The empty stream's single
///   `0x00` end marker is legal here (`good-1-lzma2-5.xz`).
/// - `need_properties`: the dictionary was reset but no LZMA chunk has
///   supplied properties since; the next LZMA chunk must be `>= 0xC0`.
/// - `ready`: the dictionary is reset and properties are set.
pub const ResetState = enum { initial, need_properties, ready };

pub const ChunkKind = enum { end, uncompressed, lzma };

/// What one control byte asks of the decoder; `classify` produces it and the
/// caller performs the steps against its own dictionary, LZMA state, and
/// input.
pub const Action = struct {
    kind: ChunkKind,
    /// Reset the dictionary (control `0x01` or `>= 0xE0`).
    reset_dictionary: bool,
    /// Reset the LZMA state and probabilities (`>= 0xA0`, or the properties
    /// byte's reset for `>= 0xC0`).
    reset_state: bool,
    /// Read a properties byte next (`>= 0xC0`).
    read_properties: bool,
    next_state: ResetState,
};

/// Apply one control byte to the reset state (`lzma2_decode`'s
/// `SEQ_CONTROL` case): the empty stream ends, a first non-reset chunk is
/// `BadLzma2Reset`, a reserved control byte is `BadLzma2Control`, an LZMA
/// chunk while properties are needed is `BadLzma2Reset`, and `control >=
/// 0xC0` supplies properties and clears the property requirement.
pub fn classify(state: ResetState, control: u8) Error!Action {
    if (control == 0x00) {
        return .{
            .kind = .end,
            .reset_dictionary = false,
            .reset_state = false,
            .read_properties = false,
            .next_state = state,
        };
    }
    const dict_reset = control >= 0xe0 or control == 1;
    if (!dict_reset and state == .initial) return error.BadLzma2Reset;
    if (control >= 0x80) {
        const reads_properties = control >= 0xc0;
        if (!reads_properties and state == .need_properties) return error.BadLzma2Reset;
        const next: ResetState = if (reads_properties) .ready else state;
        return .{
            .kind = .lzma,
            .reset_dictionary = dict_reset,
            .reset_state = control >= 0xa0,
            .read_properties = reads_properties,
            .next_state = next,
        };
    }
    if (control > 2) return error.BadLzma2Control;
    const next: ResetState = if (dict_reset) .need_properties else state;
    return .{
        .kind = .uncompressed,
        .reset_dictionary = dict_reset,
        .reset_state = false,
        .read_properties = false,
        .next_state = next,
    };
}

pub const RunStatus = enum { done, paused };

/// Decode one LZMA chunk's symbols into `sink`: `unpacked` is the chunk's
/// declared uncompressed size, and returns `.paused` between symbols when
/// the sink's room cannot hold the worst-case next symbol (so the streaming
/// reader can hand bytes to the consumer and resume). On completion the
/// range decoder must be at `Code == 0` with every compressed byte consumed
/// (`lzma_decoder.c`'s end check; `lzma2_decoder.c` then requires the exact
/// compressed size). The LZMA-level end marker is not allowed inside LZMA2:
/// `.eopm` maps to `UnexpectedEopm`.
pub fn decodeLzmaChunk(
    comptime IO: type,
    state: *lzma.State,
    rc: *range.Decoder,
    sink: *IO,
    unpacked: *u32,
) error{
    BufferTooSmall,
    DecompressedSizeMismatch,
    CompressedSizeMismatch,
    CorruptInput,
    BadMatchDistance,
    UnexpectedEopm,
}!RunStatus {
    while (unpacked.* > 0) {
        const needed = @min(max_match_len, unpacked.*);
        if (sink.shouldPause(needed)) return .paused;
        const symbol = try state.decodeSymbol(rc, IO, sink);
        switch (symbol) {
            .literal => |byte| {
                try sink.writeByte(byte);
                unpacked.* -= 1;
            },
            .match => |m| {
                if (m.len > unpacked.*) return error.DecompressedSizeMismatch;
                try sink.writeMatch(m.dist0, m.len);
                unpacked.* -= m.len;
            },
            .eopm => return error.UnexpectedEopm,
        }
    }
    try rc.finish();
    return .done;
}

/// Copy one uncompressed chunk's payload into `sink`, from `pos.*` to
/// `data.len`, in the batches the sink can take right now; `.paused` when
/// its serving room is exhausted, so the streaming reader can drain and
/// resume (`lzma2_decode`'s `SEQ_COPY` with `dict_write`).
pub fn copyUncompressedChunk(
    comptime IO: type,
    sink: *IO,
    data: []const u8,
    pos: *usize,
) error{BufferTooSmall}!RunStatus {
    while (pos.* < data.len) {
        const remaining = data.len - pos.*;
        const n = sink.uncompressedBatch(remaining);
        if (n == 0) return .paused;
        assert(n <= remaining);
        try sink.writeSlice(data[pos.*..][0..n]);
        pos.* += n;
    }
    return .done;
}

// ---------------------------------------------------------------------------
// Tests. Spec: xz-file-format.txt §5.3.1 (the dictionary property);
// lzma-specification.txt "The new scheme to encode LZMA properties"
// (lc + lp <= 4); liblzma 5.8.4 lzma2_decoder.c (`lzma2_decode`,
// `lzma_lzma2_props_decode`) and lzma_decoder.c for the chunk wire format
// and reset rules. The raw vectors are Python 3.14 lzma FORMAT_RAW LZMA2
// probes (dict 4096), and the EOPM vector is the LZMA chunk payload of XZ
// Utils 5.8.4 `tests/files/bad-1-lzma2-7.xz` (0BSD).
// ---------------------------------------------------------------------------

fn hex(comptime text: []const u8) [text.len / 2]u8 {
    @setEvalBranchQuota(100_000);
    comptime assert(text.len % 2 == 0);
    var bytes: [text.len / 2]u8 = undefined;
    for (&bytes, 0..) |*byte, i| {
        byte.* = std.fmt.parseInt(u8, text[i * 2 ..][0..2], 16) catch unreachable;
    }
    return bytes;
}

/// A linear in-memory sink with a draining limit: the history is `data`,
/// and the serve room is `limit - len`; raising `limit` simulates the
/// consumer draining the serving region.
const TestSink = struct {
    data: [1024]u8 = undefined,
    len: usize = 0,
    limit: usize = 1024,
    epoch: usize = 0,

    pub fn room(self: *const TestSink) usize {
        return self.limit - self.len;
    }

    pub fn shouldPause(self: *const TestSink, needed: usize) bool {
        return self.room() < needed;
    }

    pub fn uncompressedBatch(self: *const TestSink, remaining: usize) usize {
        return @min(remaining, self.room());
    }

    pub fn put(self: *TestSink, byte: u8) void {
        assert(self.len < self.data.len);
        self.data[self.len] = byte;
        self.len += 1;
    }

    pub fn get(self: *const TestSink, dist0: u32) u8 {
        return self.data[self.len - 1 - @as(usize, dist0)];
    }

    pub fn producedSinceReset(self: *const TestSink) u64 {
        return self.len - self.epoch;
    }

    pub fn writeByte(self: *TestSink, byte: u8) error{BufferTooSmall}!void {
        if (self.room() == 0) return error.BufferTooSmall;
        self.put(byte);
    }

    pub fn writeSlice(self: *TestSink, bytes: []const u8) error{BufferTooSmall}!void {
        if (self.room() < bytes.len) return error.BufferTooSmall;
        fastmem.copy(u8, self.data[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
    }

    pub fn writeMatch(self: *TestSink, dist0: u32, len: u32) error{BufferTooSmall}!void {
        if (self.room() < len) return error.BufferTooSmall;
        var i: u32 = 0;
        while (i < len) : (i += 1) self.put(self.get(dist0));
    }
};

/// Decode one LZMA chunk payload to completion through `decodeLzmaChunk`.
fn decodeLzmaVector(props: u8, payload: []const u8, unpacked_len: u32, expected: []const u8) !void {
    var probs: lzma.Probs = undefined;
    var state: lzma.State = .init(&probs);
    try state.setProperties(props);
    state.dict_size = 4096;
    state.resetState();
    var rc: range.Decoder = try .init(payload);
    var sink: TestSink = .{};
    var unpacked = unpacked_len;
    const status = try decodeLzmaChunk(TestSink, &state, &rc, &sink, &unpacked);
    try testing.expectEqual(RunStatus.done, status);
    try testing.expectEqual(@as(u32, 0), unpacked);
    try testing.expectEqual(expected.len, sink.len);
    try testing.expectEqualSlices(u8, expected, sink.data[0..sink.len]);
}

test "lzma2: the dictionary size property" {
    // xz-file-format.txt §5.3.1 — codes 0..40; code 40 is 4 GiB - 1.
    try testing.expectEqual(@as(u32, 4 * 1024), try dictionarySize(0));
    try testing.expectEqual(@as(u32, 6 * 1024), try dictionarySize(1));
    try testing.expectEqual(@as(u32, 8 * 1024), try dictionarySize(2));
    try testing.expectEqual(@as(u32, 12 * 1024), try dictionarySize(3));
    try testing.expectEqual(@as(u32, 16 * 1024), try dictionarySize(4));
    try testing.expectEqual(@as(u32, 64 * 1024), try dictionarySize(8));
    try testing.expectEqual(@as(u32, 8 * 1024 * 1024), try dictionarySize(22));
    try testing.expectEqual(@as(u32, 64 * 1024 * 1024), try dictionarySize(28));
    try testing.expectEqual(@as(u32, 0xffff_ffff), try dictionarySize(40));
    // Reserved bits (0x40, 0x80) and codes above 40 are refused.
    for ([_]u8{ 41, 42, 63, 0x40, 0x41, 0x80, 0xc0, 0xff }) |props| {
        try testing.expectError(error.BadFilterProperties, dictionarySize(props));
    }
}

test "lzma2: the reset state machine follows liblzma's control rules" {
    // liblzma lzma2_decoder.c `lzma2_decode`, SEQ_CONTROL. initial: only 0x00,
    // 0x01, and >= 0xE0 are legal; need_properties: LZMA chunks must be >=
    // 0xC0; ready allows every defined control.
    const end = try classify(.initial, 0x00);
    try testing.expectEqual(ChunkKind.end, end.kind);
    try testing.expectEqual(ResetState.initial, end.next_state);
    try testing.expectError(error.BadLzma2Reset, classify(.initial, 0x02));
    try testing.expectError(error.BadLzma2Reset, classify(.initial, 0x03));
    try testing.expectError(error.BadLzma2Reset, classify(.initial, 0x80));
    try testing.expectError(error.BadLzma2Reset, classify(.initial, 0xc0));
    try testing.expectError(error.BadLzma2Reset, classify(.initial, 0xa0));

    const first_raw = try classify(.initial, 0x01);
    try testing.expectEqual(ChunkKind.uncompressed, first_raw.kind);
    try testing.expect(first_raw.reset_dictionary);
    try testing.expectEqual(ResetState.need_properties, first_raw.next_state);

    const first_lzma = try classify(.initial, 0xe0);
    try testing.expectEqual(ChunkKind.lzma, first_lzma.kind);
    try testing.expect(first_lzma.reset_dictionary);
    try testing.expect(first_lzma.reset_state);
    try testing.expect(first_lzma.read_properties);
    try testing.expectEqual(ResetState.ready, first_lzma.next_state);

    // need_properties: 0x80..0xBF are reset errors, 0xC0..0xFF carry props,
    // 0x01 resets again, 0x02 keeps the requirement.
    try testing.expectError(error.BadLzma2Reset, classify(.need_properties, 0x80));
    try testing.expectError(error.BadLzma2Reset, classify(.need_properties, 0x9f));
    try testing.expectError(error.BadLzma2Reset, classify(.need_properties, 0xa0));
    try testing.expectError(error.BadLzma2Reset, classify(.need_properties, 0xbf));
    const props_from_need = try classify(.need_properties, 0xc0);
    try testing.expectEqual(ChunkKind.lzma, props_from_need.kind);
    try testing.expect(props_from_need.read_properties);
    try testing.expect(!props_from_need.reset_dictionary);
    try testing.expect(props_from_need.reset_state);
    try testing.expectEqual(ResetState.ready, props_from_need.next_state);
    const raw_from_need = try classify(.need_properties, 0x02);
    try testing.expectEqual(ChunkKind.uncompressed, raw_from_need.kind);
    try testing.expectEqual(ResetState.need_properties, raw_from_need.next_state);

    // ready: every defined control; 0x03..0x7F are reserved.
    for ([_]u8{ 0x03, 0x10, 0x7f }) |control| {
        try testing.expectError(error.BadLzma2Control, classify(.ready, control));
    }
    const cont = try classify(.ready, 0x80);
    try testing.expectEqual(ChunkKind.lzma, cont.kind);
    try testing.expect(!cont.reset_state);
    try testing.expect(!cont.read_properties);
    try testing.expectEqual(ResetState.ready, cont.next_state);
    const state_reset = try classify(.ready, 0xa0);
    try testing.expectEqual(ChunkKind.lzma, state_reset.kind);
    try testing.expect(state_reset.reset_state);
    try testing.expect(!state_reset.read_properties);
    const new_props = try classify(.ready, 0xc0);
    try testing.expect(new_props.reset_state);
    try testing.expect(new_props.read_properties);
    try testing.expect(!new_props.reset_dictionary);
    const dict_lzma = try classify(.ready, 0xc1);
    try testing.expect(dict_lzma.reset_state);
    try testing.expect(dict_lzma.read_properties);
    const last_raw = try classify(.ready, 0x01);
    try testing.expect(last_raw.reset_dictionary);
    try testing.expectEqual(ResetState.need_properties, last_raw.next_state);
    const last_lzma = try classify(.ready, 0xf0);
    try testing.expect(last_lzma.reset_dictionary);
    try testing.expect(last_lzma.read_properties);
    try testing.expectEqual(ResetState.ready, last_lzma.next_state);
}

test "lzma2: raw LZMA chunks decode at the dict 4096 property corners" {
    // Python lzma FORMAT_RAW LZMA2 chunks (dict 4096) for the 900-byte text
    // "the quick brown fox jumps over the lazy dog. " x 20. Props: 0x00
    // (lc=0 lp=0 pb=0), 0x04 (lc=4 lp=0 pb=0), 0x0b (lc=2 lp=1 pb=0),
    // 0xd8 (lc=0 lp=4 pb=4). Each payload starts with the range init's 0x00.
    const text = repeat.repeatString("the quick brown fox jumps over the lazy dog. ", 20);
    try decodeLzmaVector(0x00, &hex(
        "003a1b37be682f53f84a53426b514abecc5f847df3ef5061ad2952ca442c603e09" ++
            "266b3fecb03e35d3097b513bc38756153fc6a200",
    ), 900, text);
    try decodeLzmaVector(0x04, &hex(
        "003a1ad9d47385b07d07fed852deebb0bb9ebe60fc5a8207f6c57c3a28804368d0" ++
            "cd6b74da4f5edd1bb39c0edca334e693d66f3c4bcdf300",
    ), 900, text);
    try decodeLzmaVector(0x0b, &hex(
        "003a1ad9d4739be4d53676579345740fa8af375ca855fbac9fc4c2fa9d25682a43" ++
            "03b5b4a8849340177308e9103e2890b3176be201603400",
    ), 900, text);
    try decodeLzmaVector(0xd8, &hex(
        "003a1a08a20389d4d26335880c472379dcdc2035612d272b0d200e31ac647aafc0" ++
            "c5181545b6b5d3130f34056fc6bdcaed1a471572cb4ab954c30600",
    ), 900, text);
}

test "lzma2: the abc probe decodes and a trailing byte is CompressedSizeMismatch" {
    // Python lzma FORMAT_RAW LZMA2, dict 4096, lc=3 lp=0 pb=2, input
    // "abcabcabcabcabcabc" (18 bytes): the chunk payload is 9 bytes.
    const payload = hex("00309888aa0207d000");
    try decodeLzmaVector(0x5d, &payload, 18, "abcabcabcabcabcabc");
    // A leftover compressed byte is rejected by the range finish.
    const with_tail = hex("00309888aa0207d00000");
    var probs: lzma.Probs = undefined;
    var state: lzma.State = .init(&probs);
    try state.setProperties(0x5d);
    state.dict_size = 4096;
    state.resetState();
    var rc: range.Decoder = try .init(&with_tail);
    var sink: TestSink = .{};
    var unpacked: u32 = 18;
    try testing.expectError(
        error.CompressedSizeMismatch,
        decodeLzmaChunk(TestSink, &state, &rc, &sink, &unpacked),
    );
}

test "lzma2: a pausing sink resumes the LZMA chunk loop" {
    // The same 900-byte vector with a 400-byte serving limit pauses between
    // symbols once room < the worst-case next symbol; raising the limit
    // drains the consumer and resumes exactly where it stopped.
    const text = repeat.repeatString("the quick brown fox jumps over the lazy dog. ", 20);
    const payload = hex(
        "003a1ad9d47385b07d07fed852deebb0bb9ebe60fc5a8207f6c57c3a28804368d0" ++
            "cd6b74da4f5edd1bb39c0edca334e693d66f3c4bcdf300",
    );
    var probs: lzma.Probs = undefined;
    var state: lzma.State = .init(&probs);
    try state.setProperties(0x04);
    state.dict_size = 4096;
    state.resetState();
    var rc: range.Decoder = try .init(&payload);
    var sink: TestSink = .{ .limit = 400 };
    var unpacked: u32 = 900;
    var pauses: usize = 0;
    while (true) {
        const status = try decodeLzmaChunk(TestSink, &state, &rc, &sink, &unpacked);
        if (status == .done) break;
        pauses += 1;
        try testing.expect(sink.len > 0);
        sink.limit = @min(sink.limit + 400, sink.data.len);
    }
    try testing.expect(pauses >= 1);
    try testing.expectEqual(@as(u32, 0), unpacked);
    try testing.expectEqual(text.len, sink.len);
    try testing.expectEqualStrings(text, sink.data[0..sink.len]);
}

test "lzma2: an LZMA-level end marker inside a chunk is CorruptInput" {
    // XZ Utils 5.8.4 tests/files/bad-1-lzma2-7.xz (0BSD): control 0xE0,
    // usz 457, csz 344, props 0x5D, then a 344-byte LZMA chunk with an
    // LZMA-level end marker after the 457 bytes. LZMA2 sets allow_eopm false
    // (lzma2_decoder.c passes false to set_uncompressed), so liblzma's
    // lzma_decode rejects it at the end check: after 457 bytes decode, the
    // range decoder's Code is not zero (`rc_is_finished`).
    const payload = hex(
        "00261bca46675af277b87d86d841db0535cd83a57c12a505db90bd2f14d371127c4dcd11a9e36501" ++
            "2e86498692423252942e105fb78e8ffdf51bc62601f0b3bbbb6ec57a96e1dfc834c3f54f83062851" ++
            "8164f9806a7147d0e2a6d60d6431cf8a3062fb73354a1005c4ceefb4fed38536e0e967c0f0b5a11e" ++
            "525854dd4056f89bf359f1d6e07a06563c3dbd1581bb3aeb850e12aab160596cbe408e8dae019628" ++
            "7a13713c53873593bae225eab535ae504ebee0dd0cba8ac3f02417f6f0e4ccdbbd272bb7abc19562" ++
            "b0bf8095a808027fd1d62b778d1c6ecea5d9da5dd3e68bb5e77941a6d39e7d27bc4999850bf10e45" ++
            "1efb2af7d70e7ccff0f45248187b114bf1b9a981e9270a37c355bdb455dbadb7df799f46b5954b79" ++
            "7b11d92d13e308d5a184a0413b6e11d336f97a555410df06e14cd75749bd66697d1ba0e18368081d" ++
            "a0fd34869e0dc1201b6575dd3b5f73cac283ffffe86a51d8",
    );
    var probs: lzma.Probs = undefined;
    var state: lzma.State = .init(&probs);
    try state.setProperties(0x5d);
    state.dict_size = 4096;
    state.resetState();
    var rc: range.Decoder = try .init(&payload);
    var sink: TestSink = .{};
    var unpacked: u32 = 457;
    try testing.expectError(
        error.CorruptInput,
        decodeLzmaChunk(TestSink, &state, &rc, &sink, &unpacked),
    );
    try testing.expectEqual(@as(u32, 0), unpacked);
    try testing.expectEqual(@as(usize, 457), sink.len);
}

test "lzma2: the uncompressed chunk copy pauses and resumes in batches" {
    // lzma2_decoder.c SEQ_COPY / dict_write: an uncompressed chunk's bytes go
    // straight into the dictionary and the check; the copy pauses when the
    // serving room is exhausted and resumes at the next byte.
    const data = "0123456789";
    var sink: TestSink = .{ .limit = 4 };
    var pos: usize = 0;
    try testing.expectEqual(
        RunStatus.paused,
        try copyUncompressedChunk(TestSink, &sink, data, &pos),
    );
    try testing.expectEqual(@as(usize, 4), pos);
    try testing.expectEqualStrings("0123", sink.data[0..sink.len]);
    sink.limit = 8;
    try testing.expectEqual(
        RunStatus.paused,
        try copyUncompressedChunk(TestSink, &sink, data, &pos),
    );
    try testing.expectEqual(@as(usize, 8), pos);
    sink.limit = 10;
    try testing.expectEqual(
        RunStatus.done,
        try copyUncompressedChunk(TestSink, &sink, data, &pos),
    );
    try testing.expectEqual(@as(usize, 10), pos);
    try testing.expectEqualStrings(data, sink.data[0..sink.len]);
}
