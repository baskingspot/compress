//! The LZMA1 core decoder (`docs/specs/lzma-specification.txt`): the
//! probability model, the literal, length and distance decoders, the 12-state
//! machine, and the four repeat distances.
//!
//! LZMA2 is the only caller (the `.lzma` format is out of scope), so the
//! tables are sized for the LZMA2 property range `lc + lp <= 4` with
//! `lc, lp, pb <= 4`: `Probs` is 14,135 16-bit counters (28,270 bytes). The
//! table and the history are caller-owned; the core emits one symbol at a
//! time (a literal, a match's zero-based distance and length, or the end
//! marker) and leaves output to the LZMA2 chunk layer.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const fastmem = @import("fastmem");

const range = @import("range.zig");

/// `kNumStates`.
pub const states = 12;
/// `kNumPosBitsMax`: `IsMatch` and `IsRep0Long` are indexed by
/// `(state << 4) + posState`.
pub const pos_bits_max = 4;
/// `POS_STATES_MAX`: the widest `pb <= 4` table.
pub const pos_states_max = 1 << pos_bits_max;
/// `0x300` counters per literal coder: 0x100 normal + 0x200 matched paths.
pub const literal_coder_size = 0x300;
/// LZMA2's `lc + lp <= 4`, the largest literal-coder table set.
pub const max_lc_lp = 4;
/// `LITERAL_CODERS_MAX * LITERAL_CODER_SIZE`.
pub const lit_probs_max = literal_coder_size << max_lc_lp;
/// `PROB_INIT_VAL`: the 11-bit probability counter's initial value.
pub const prob_init: u16 = (1 << 11) / 2;
/// `MATCH_LEN_MIN` and `MATCH_LEN_MAX`.
pub const match_len_min = 2;
pub const match_len_max = 273;
/// Distance slots 4..13 use the reverse-tree `PosDecoders` table.
pub const dist_model_start = 4;
pub const dist_model_end = 14;
/// The low alignment bits use the 4-bit reverse `AlignDecoder`.
pub const align_bits = 4;

pub const DecodeError = error{
    CompressedSizeMismatch,
    BadMatchDistance,
};

/// One length decoder (`CLenDecoder`): the two choice bits, the per-posState
/// low and mid trees, and the shared high tree. 514 counters.
pub const LenProbs = struct {
    choice: u16,
    choice2: u16,
    low: [pos_states_max][8]u16,
    mid: [pos_states_max][8]u16,
    high: [256]u16,
};

/// The whole probability model: 1,847 fixed counters (the state machine, the
/// distance slots, the two length decoders) plus up to 12,288 literal
/// counters for `lc + lp = 4`.
pub const Probs = struct {
    is_match: [states * pos_states_max]u16,
    is_rep: [states]u16,
    is_rep_g0: [states]u16,
    is_rep_g1: [states]u16,
    is_rep_g2: [states]u16,
    is_rep0_long: [states * pos_states_max]u16,
    pos_slot: [4][64]u16,
    /// The spec's `PosDecoders[115]`; index 0 is unused, as in the spec.
    pos_decoders: [1 + 128 - dist_model_end]u16,
    pos_align: [16]u16,
    len: LenProbs,
    rep_len: LenProbs,
    lit: [lit_probs_max]u16,
};

/// What one decoded symbol is. `match.len` is the real length (2..273 for a
/// match; 1 for a short rep).
pub const Decoded = union(enum) {
    literal: u8,
    match: Match,
    eopm,
};

pub const Match = struct {
    /// Zero-based match distance; the real distance is `dist0 + 1`.
    dist0: u32,
    /// Real match length, 1..273.
    len: u32,
};

/// The decoded LZMA properties (`lc`, `lp`, `pb`). LZMA2 (and liblzma's
/// `is_lclppb_valid`) requires `lc <= 4`, `lp <= 4`, `lc + lp <= 4`, and
/// `pb <= 4`.
pub const Properties = struct {
    lc: u8,
    lp: u8,
    pb: u8,
};

/// Decode the properties byte `(pb * 5 + lp) * 9 + lc` and validate the LZMA2
/// range (`lzma-specification.txt`, "The new scheme to encode LZMA
/// properties"; liblzma `lzma_lzma_lclppb_decode`/`is_lclppb_valid`).
pub fn decodeProperties(props: u8) error{BadLzmaProperties}!Properties {
    if (props >= 9 * 5 * 5) return error.BadLzmaProperties;
    const lc: u8 = props % 9;
    const rest: u8 = props / 9;
    const lp: u8 = rest % 5;
    const pb: u8 = rest / 5;
    if (lc > 4 or lp > 4 or lc + lp > 4 or pb > 4) return error.BadLzmaProperties;
    return .{ .lc = lc, .lp = lp, .pb = pb };
}

/// The LZMA decoder state that persists across symbols and across LZMA2
/// chunks that do not reset it: the property values, the dictionary size,
/// the 12-state machine, and the four repeat distances. `resetState` resets
/// the probabilities and these fields (LZMA2's state reset), not the
/// dictionary.
pub const State = struct {
    probs: *Probs,
    lc: u8,
    lp: u8,
    pb: u8,
    dict_size: u32,
    state: u8,
    reps: [4]u32,

    pub fn init(probs: *Probs) State {
        return .{
            .probs = probs,
            .lc = 0,
            .lp = 0,
            .pb = 0,
            .dict_size = 0,
            .state = 0,
            .reps = .{ 0, 0, 0, 0 },
        };
    }

    /// Decode and store a properties byte. Does not touch the probabilities;
    /// the caller follows with `resetState` (LZMA2's control >= 0xC0).
    pub fn setProperties(self: *State, props: u8) error{BadLzmaProperties}!void {
        const p = try decodeProperties(props);
        self.lc = p.lc;
        self.lp = p.lp;
        self.pb = p.pb;
    }

    /// Reset the probability tables for the current `lc + lp`, the state,
    /// and the repeat distances (`lzma_decoder_reset`). The dictionary size
    /// and property values stay.
    pub fn resetState(self: *State) void {
        resetProbs(self.probs, self.lc + self.lp);
        self.state = 0;
        self.reps = .{ 0, 0, 0, 0 };
    }

    /// Decode one symbol: a literal, a match (with its zero-based distance
    /// and real length), or the end marker. The history interface `Sink`
    /// supplies the bytes already decoded since the last dictionary reset
    /// (`get(dist0)`) and the count of them (`producedSinceReset()`).
    pub fn decodeSymbol(
        self: *State,
        rc: *range.Decoder,
        comptime Sink: type,
        sink: *const Sink,
    ) DecodeError!Decoded {
        const produced = sink.producedSinceReset();
        const pos_state: usize = @intCast(produced & posMask(self.pb));
        const state2: usize = @as(usize, self.state) * pos_states_max + pos_state;
        if (try rc.decodeBit(&self.probs.is_match[state2]) == 0) {
            return self.decodeLiteral(rc, Sink, sink, produced);
        }
        if (try rc.decodeBit(&self.probs.is_rep[self.state]) == 0) {
            return self.decodeSimpleMatch(rc, produced, pos_state);
        }
        return self.decodeRepMatch(rc, produced, pos_state, state2);
    }

    /// The literal symbol, including the matched-literal path when the
    /// previous symbol was not a literal (`state >= 7`; the spec's C code and
    /// liblzma's `is_literal_state`, against the prose's "State > 7" slip).
    fn decodeLiteral(
        self: *State,
        rc: *range.Decoder,
        comptime Sink: type,
        sink: *const Sink,
        produced: u64,
    ) DecodeError!Decoded {
        const prev_byte: u32 = if (produced == 0) 0 else sink.get(0);
        const pos_lp: u64 = (produced & posMask(self.lp)) << @intCast(self.lc);
        const prev_bits: u32 = if (self.lc == 0) 0 else prev_byte >> @intCast(8 - self.lc);
        const lit_state: usize = @intCast(pos_lp | prev_bits);
        const lit_probs = self.probs.lit[lit_state * literal_coder_size ..][0..literal_coder_size];
        var symbol: u32 = 1;
        if (self.state >= 7) {
            // The matched-literal path reads the byte at `rep0 + 1`; the
            // distance must still be in the history.
            const rep0 = self.reps[0];
            if (!validDistance(self, produced, rep0)) return error.BadMatchDistance;
            var match_byte: u32 = sink.get(rep0);
            while (symbol < 0x100) {
                const match_bit: u32 = (match_byte >> 7) & 1;
                match_byte <<= 1;
                const index: usize = @intCast(((1 + match_bit) << 8) + symbol);
                const bit = try rc.decodeBit(&lit_probs[index]);
                symbol = (symbol << 1) | bit;
                if (match_bit != bit) break;
            }
        }
        while (symbol < 0x100) {
            const bit = try rc.decodeBit(&lit_probs[@intCast(symbol)]);
            symbol = (symbol << 1) | bit;
        }
        self.state = updateLiteral(self.state);
        return .{ .literal = @intCast(symbol - 0x100) };
    }

    /// A Simple Match: shift the repeat distances, decode the length, update
    /// the state, decode the new distance, and validate it. A decoded
    /// distance of 0xFFFFFFFF is the end marker.
    fn decodeSimpleMatch(
        self: *State,
        rc: *range.Decoder,
        produced: u64,
        pos_state: usize,
    ) DecodeError!Decoded {
        self.reps[3] = self.reps[2];
        self.reps[2] = self.reps[1];
        self.reps[1] = self.reps[0];
        const len0 = try decodeLen(rc, &self.probs.len, pos_state);
        self.state = updateMatch(self.state);
        const dist0 = try self.decodeDistance(rc, len0);
        if (dist0 == 0xffff_ffff) return .eopm;
        if (!validDistance(self, produced, dist0)) return error.BadMatchDistance;
        self.reps[0] = dist0;
        return .{ .match = .{ .dist0 = dist0, .len = len0 + match_len_min } };
    }

    /// A Rep Match (including the one-byte Short Rep): pick a repeat
    /// distance, decode the length (except for Short Rep), and validate the
    /// distance against the history.
    fn decodeRepMatch(
        self: *State,
        rc: *range.Decoder,
        produced: u64,
        pos_state: usize,
        state2: usize,
    ) DecodeError!Decoded {
        // "There cannot be a match if we haven't produced any output".
        if (produced == 0) return error.BadMatchDistance;
        if (try rc.decodeBit(&self.probs.is_rep_g0[self.state]) == 0) {
            if (try rc.decodeBit(&self.probs.is_rep0_long[state2]) == 0) {
                if (!validDistance(self, produced, self.reps[0])) {
                    return error.BadMatchDistance;
                }
                self.state = updateShortRep(self.state);
                return .{ .match = .{ .dist0 = self.reps[0], .len = 1 } };
            }
        } else if (try rc.decodeBit(&self.probs.is_rep_g1[self.state]) == 0) {
            const distance = self.reps[1];
            self.reps[1] = self.reps[0];
            self.reps[0] = distance;
        } else if (try rc.decodeBit(&self.probs.is_rep_g2[self.state]) == 0) {
            const distance = self.reps[2];
            self.reps[2] = self.reps[1];
            self.reps[1] = self.reps[0];
            self.reps[0] = distance;
        } else {
            const distance = self.reps[3];
            self.reps[3] = self.reps[2];
            self.reps[2] = self.reps[1];
            self.reps[1] = self.reps[0];
            self.reps[0] = distance;
        }
        const len0 = try decodeLen(rc, &self.probs.rep_len, pos_state);
        self.state = updateRep(self.state);
        if (!validDistance(self, produced, self.reps[0])) return error.BadMatchDistance;
        return .{ .match = .{ .dist0 = self.reps[0], .len = len0 + match_len_min } };
    }

    /// `DecodeDistance`: the 6-bit posSlot from the length-selected tree,
    /// then either the slot itself (< 4), a reverse tree (`posSlot` 4..13),
    /// or direct bits plus the 4-bit reverse align tree (>= 14). Returns the
    /// zero-based distance; 0xFFFFFFFF is the end marker.
    fn decodeDistance(self: *State, rc: *range.Decoder, len0: u32) DecodeError!u32 {
        const len_state: usize = @intCast(@min(len0, 3));
        const pos_slot = try rc.decodeBitTree(self.probs.pos_slot[len_state][0..], 6);
        if (pos_slot < dist_model_start) return pos_slot;
        const num_direct: u5 = @intCast((pos_slot >> 1) - 1);
        var dist: u32 = (2 | (pos_slot & 1)) << num_direct;
        if (pos_slot < dist_model_end) {
            const base: usize = dist - pos_slot;
            dist += try rc.decodeBitTreeReverse(self.probs.pos_decoders[base..], num_direct);
            return dist;
        }
        const mid_bits: u5 = @intCast(num_direct - align_bits);
        const high = try rc.decodeDirectBits(mid_bits);
        dist +%= high << align_bits;
        dist +%= try rc.decodeBitTreeReverse(self.probs.pos_align[0..], align_bits);
        return dist;
    }

    /// The spec's distance checks: `dist0 < dictSize` and `dist0 < produced`
    /// (validDistance). `dict_size` is the LZMA2 filter's dictionary size.
    fn validDistance(self: *const State, produced: u64, dist0: u32) bool {
        if (dist0 >= self.dict_size) return false;
        return @as(u64, dist0) < produced;
    }
};

/// The `(1 << bits) - 1` low-bits mask used for `posState` and the literal
/// position context. Shared by the decoder and encoder position contexts.
pub fn posMask(bits: u8) u64 {
    return (@as(u64, 1) << @intCast(bits)) - 1;
}

/// Reset the probability model's fixed tables and the `1 << lc_lp` literal
/// coder tables to `prob_init`. Shared by the LZMA decoder's state reset and
/// the encoder's state reset (LZMA2's state-reset chunk modes).
pub fn resetProbs(probs: *Probs, lc_lp: u8) void {
    fastmem.set(u16, probs.is_match[0..], prob_init);
    fastmem.set(u16, probs.is_rep[0..], prob_init);
    fastmem.set(u16, probs.is_rep_g0[0..], prob_init);
    fastmem.set(u16, probs.is_rep_g1[0..], prob_init);
    fastmem.set(u16, probs.is_rep_g2[0..], prob_init);
    fastmem.set(u16, probs.is_rep0_long[0..], prob_init);
    for (&probs.pos_slot) |*tree| fastmem.set(u16, tree[0..], prob_init);
    fastmem.set(u16, probs.pos_decoders[0..], prob_init);
    fastmem.set(u16, probs.pos_align[0..], prob_init);
    resetLen(&probs.len);
    resetLen(&probs.rep_len);
    const shift: u4 = @intCast(lc_lp);
    const lit_count: usize = @as(usize, literal_coder_size) << shift;
    fastmem.set(u16, probs.lit[0..lit_count], prob_init);
}

fn resetLen(len: *LenProbs) void {
    len.choice = prob_init;
    len.choice2 = prob_init;
    for (&len.low) |*tree| fastmem.set(u16, tree[0..], prob_init);
    for (&len.mid) |*tree| fastmem.set(u16, tree[0..], prob_init);
    fastmem.set(u16, len.high[0..], prob_init);
}

/// `CLenDecoder::Decode`: 0..271, the zero-based match length (`+ 2` for the
/// real length).
fn decodeLen(rc: *range.Decoder, len: *LenProbs, pos_state: usize) range.StepError!u32 {
    if (try rc.decodeBit(&len.choice) == 0) {
        return rc.decodeBitTree(len.low[pos_state][0..], 3);
    }
    if (try rc.decodeBit(&len.choice2) == 0) {
        return 8 + try rc.decodeBitTree(len.mid[pos_state][0..], 3);
    }
    return 16 + try rc.decodeBitTree(len.high[0..], 8);
}

/// `UpdateState_Literal`.
pub fn updateLiteral(state: u8) u8 {
    if (state < 4) return 0;
    if (state < 10) return state - 3;
    return state - 6;
}

/// `UpdateState_Match`.
pub fn updateMatch(state: u8) u8 {
    return if (state < 7) 7 else 10;
}

/// `UpdateState_Rep`.
pub fn updateRep(state: u8) u8 {
    return if (state < 7) 8 else 11;
}

/// `UpdateState_ShortRep`.
pub fn updateShortRep(state: u8) u8 {
    return if (state < 7) 9 else 11;
}

// ---------------------------------------------------------------------------
// Tests. Spec: docs/specs/lzma-specification.txt ("lzma file format" for the
// properties encoding; "The new scheme to encode LZMA properties" for the
// LZMA2 range; "The Literal Decoding", "The match length decoding", "The
// match distance decoding", "The main loop of decoder"). The compressed
// vector is the LZMA2 probe from the research note §1.2 / §6.4:
// Python lzma FORMAT_RAW, dict 4096, lc=3 lp=0 pb=2, 18 bytes of output.
// ---------------------------------------------------------------------------

/// A tiny linear history for the unit tests: the bytes decoded so far, with
/// the dictionary-reset epoch at 0.
const TestSink = struct {
    data: [64]u8 = undefined,
    len: usize = 0,
    epoch: usize = 0,

    pub fn get(self: *const TestSink, dist0: u32) u8 {
        return self.data[self.len - 1 - @as(usize, dist0)];
    }

    pub fn producedSinceReset(self: *const TestSink) u64 {
        return self.len - self.epoch;
    }

    fn put(self: *TestSink, byte: u8) void {
        assert(self.len < self.data.len);
        self.data[self.len] = byte;
        self.len += 1;
    }

    fn copy(self: *TestSink, dist0: u32, length: u32) void {
        var i: u32 = 0;
        while (i < length) : (i += 1) self.put(self.get(dist0));
    }
};

/// Decode `compressed` as one LZMA symbol stream with `props`, writing
/// exactly `expected.len` bytes into a `TestSink` and checking the range
/// finish. The probability state and the LZMA state are fresh.
fn decodeChunk(props: u8, compressed: []const u8, expected: []const u8) !void {
    var probs: Probs = undefined;
    var state: State = .init(&probs);
    try state.setProperties(props);
    state.dict_size = 4096;
    state.resetState();
    var rc: range.Decoder = try .init(compressed);
    var sink: TestSink = .{};
    while (sink.len < expected.len) {
        switch (try state.decodeSymbol(&rc, TestSink, &sink)) {
            .literal => |byte| sink.put(byte),
            .match => |m| sink.copy(m.dist0, m.len),
            .eopm => return error.UnexpectedEopm,
        }
    }
    try rc.finish();
    try testing.expectEqualSlices(u8, expected, sink.data[0..sink.len]);
}

test "lzma: the properties byte and the LZMA2 range" {
    // (pb * 5 + lp) * 9 + lc; LZMA2 requires lc, lp, pb <= 4 and lc + lp <= 4
    // (lzma-specification.txt "The new scheme to encode LZMA properties";
    // liblzma `lzma_lzma_lclppb_decode`, `is_lclppb_valid`).
    const corners = [_]struct { byte: u8, lc: u8, lp: u8, pb: u8 }{
        .{ .byte = 0x00, .lc = 0, .lp = 0, .pb = 0 },
        .{ .byte = 0x04, .lc = 4, .lp = 0, .pb = 0 },
        .{ .byte = 0x24, .lc = 0, .lp = 4, .pb = 0 },
        .{ .byte = 0x0b, .lc = 2, .lp = 1, .pb = 0 },
        .{ .byte = 0x5d, .lc = 3, .lp = 0, .pb = 2 },
        .{ .byte = 0xb4, .lc = 0, .lp = 0, .pb = 4 },
        .{ .byte = 0xb8, .lc = 4, .lp = 0, .pb = 4 },
    };
    for (corners) |c| {
        const p = try decodeProperties(c.byte);
        try testing.expectEqual(c.lc, p.lc);
        try testing.expectEqual(c.lp, p.lp);
        try testing.expectEqual(c.pb, p.pb);
    }
    // Invalid: byte >= 225; lc > 4 (0x05, 0x08); lc + lp > 4 (0x0d, 0x25).
    for ([_]u8{ 225, 0xff, 0x05, 0x08, 0x0d, 0x25 }) |byte| {
        try testing.expectError(error.BadLzmaProperties, decodeProperties(byte));
    }
}

test "lzma: the raw LZMA2 probe decodes to abcabcabcabcabcabc" {
    // Python lzma FORMAT_RAW LZMA2 chunk for "abcabcabcabcabcabc": control
    // 0xe0 (dict+state reset + props), usz-1 0x0011 (18), csz-1 0x0008 (9),
    // props 0x5d (lc=3 lp=0 pb=2), then the 9 range bytes below. The
    // compressed bytes are the LZMA chunk's payload, initialization included.
    const compressed = [_]u8{ 0x00, 0x30, 0x98, 0x88, 0xaa, 0x02, 0x07, 0xd0, 0x00 };
    try decodeChunk(0x5d, &compressed, "abcabcabcabcabcabc");
}

test "lzma: a short compressed chunk is CompressedSizeMismatch" {
    // Five zero bytes initialize the range decoder, but the first literal's
    // bits run the range below kTopValue and the chunk holds no more bytes.
    const compressed = [_]u8{ 0, 0, 0, 0, 0 };
    try testing.expectError(error.CompressedSizeMismatch, decodeChunk(0x5d, &compressed, "a"));
}
