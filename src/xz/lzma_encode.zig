//! The LZMA1 model encoder (`docs/specs/lzma-specification.txt`): the
//! probability model, the literal, length and distance encoders, the
//! 12-state machine, the four repeat distances, and the chunk parser that
//! turns input bytes into symbols.
//!
//! The model is the decoder half's mirror: it shares `lzma.Probs`, the
//! property range, the probability initial value and updates, and the state
//! transition functions with `lzma.zig`. `State` holds the persistent LZMA
//! state across LZMA2 chunks that do not reset it (probabilities, state,
//! reps); `resetState` performs a state reset, the decoder's counterpart of
//! LZMA2's state reset chunks.
//!
//! The parser is a greedy match selector with one-byte lazy lookahead over
//! the hash-chain finder in `match_encode.zig`: it scores the repeat
//! candidates and the best hash-chain match in approximate bits and picks
//! the best option, then probes `pos + 1` for a strictly longer match before
//! committing to a match. Every emitted symbol is bit-exact with what the
//! decoder reads (the `lzma.zig` symbol order and probability indices).

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const repeat = @import("../repeat.zig");
const lzma = @import("lzma.zig");
const match_encode = @import("match_encode.zig");
const range = @import("range.zig");
const range_enc = @import("range_encode.zig");

/// The encoder's persistent LZMA state. `state` and `reps` mirror the
/// decoder's; `reps` are zero-based distances (`reps[0] == 0` is distance
/// 1), and the parser passes the same array to the match finder's rep
/// probe.
pub const State = struct {
    probs: *lzma.Probs,
    lc: u8,
    lp: u8,
    pb: u8,
    /// The LZMA2 filter's dictionary size; distances are bounded by it.
    dict_size: u32,
    state: u8,
    reps: [4]u32,

    pub fn init(probs: *lzma.Probs) State {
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

    /// Set the LZMA properties (the LZMA2 props byte's `lc`, `lp`, `pb`).
    /// The caller resets the state before encoding.
    pub fn setProperties(self: *State, props: lzma.Properties) void {
        self.lc = props.lc;
        self.lp = props.lp;
        self.pb = props.pb;
    }

    /// Reset the probability tables for the current `lc + lp`, the state,
    /// and the repeat distances. The dictionary size and properties stay;
    /// the caller's match-finder history is untouched (LZMA2's state reset
    /// keeps the dictionary).
    pub fn resetState(self: *State) void {
        lzma.resetProbs(self.probs, self.lc + self.lp);
        self.state = 0;
        self.reps = .{ 0, 0, 0, 0 };
    }

    /// Encode one literal byte at absolute output position `pos` (since the
    /// dictionary reset). `prev_byte` is the previous output byte, or 0 at
    /// position 0; `match_byte` is the byte at distance `rep0 + 1` and is
    /// read only when `state >= 7` (the matched-literal path).
    pub fn encodeLiteral(
        self: *State,
        enc: *range_enc.Encoder,
        byte: u8,
        pos: u64,
        prev_byte: u8,
        match_byte: u8,
    ) void {
        const pos_state: usize = @intCast(pos & lzma.posMask(self.pb));
        const state2: usize = @as(usize, self.state) * lzma.pos_states_max + pos_state;
        enc.encodeBit(&self.probs.is_match[state2], 0);
        const pos_lp: u64 = (pos & lzma.posMask(self.lp)) << @intCast(self.lc);
        const prev_bits: u32 = if (self.lc == 0)
            0
        else
            @as(u32, prev_byte) >> @intCast(8 - self.lc);
        const lit_state: usize = @intCast(pos_lp | @as(u64, prev_bits));
        const lit_at = lit_state * lzma.literal_coder_size;
        const lit_probs = self.probs.lit[lit_at..][0..lzma.literal_coder_size];
        const value: u32 = byte;
        var symbol: u32 = 1;
        var bit_index: i32 = 7;
        if (self.state >= 7) {
            // The matched-literal path: for each bit matching `match_byte`,
            // use the `((1 + match_bit) << 8) + symbol` counter; at the
            // first differing bit, encode that bit there and continue on
            // the normal `symbol` path (exactly the decoder's loop).
            var match_shifted: u32 = match_byte;
            while (symbol < 0x100) {
                const match_bit: u32 = (match_shifted >> 7) & 1;
                match_shifted = (match_shifted << 1) & 0xff;
                const index: usize = @intCast(((1 + match_bit) << 8) + symbol);
                const bit: u32 = (value >> @intCast(bit_index)) & 1;
                enc.encodeBit(&lit_probs[index], bit);
                symbol = (symbol << 1) | bit;
                bit_index -= 1;
                if (match_bit != bit) break;
            }
        }
        while (symbol < 0x100) {
            const bit: u32 = (value >> @intCast(bit_index)) & 1;
            enc.encodeBit(&lit_probs[symbol], bit);
            symbol = (symbol << 1) | bit;
            bit_index -= 1;
        }
        self.state = lzma.updateLiteral(self.state);
    }

    /// Encode a Simple Match: zero-based distance `dist0` and real length
    /// `len` (2..273). Shifts the repeat distances, encodes the length with
    /// `LenCoder`, updates the state, then encodes the distance.
    pub fn encodeMatch(
        self: *State,
        enc: *range_enc.Encoder,
        dist0: u32,
        len: u32,
        pos: u64,
    ) void {
        assert(len >= lzma.match_len_min);
        assert(len <= lzma.match_len_max);
        assert(dist0 < self.dict_size);
        assert(@as(u64, dist0) < pos);
        const pos_state: usize = @intCast(pos & lzma.posMask(self.pb));
        const state2: usize = @as(usize, self.state) * lzma.pos_states_max + pos_state;
        const old = self.state;
        enc.encodeBit(&self.probs.is_match[state2], 1);
        enc.encodeBit(&self.probs.is_rep[old], 0);
        self.reps[3] = self.reps[2];
        self.reps[2] = self.reps[1];
        self.reps[1] = self.reps[0];
        const len0 = len - lzma.match_len_min;
        encodeLen(enc, &self.probs.len, pos_state, len0);
        self.state = lzma.updateMatch(old);
        encodeDistance(enc, self.probs, len0, dist0);
        self.reps[0] = dist0;
    }

    /// Encode a Rep Match at `index` (0..3) with real length `len`. Index 0
    /// with `len == 1` is the Short Rep; every other rep has `len >= 2`.
    pub fn encodeRep(
        self: *State,
        enc: *range_enc.Encoder,
        index: u2,
        len: u32,
        pos: u64,
    ) void {
        assert(len >= 1);
        assert(len <= lzma.match_len_max);
        if (index != 0) assert(len >= lzma.match_len_min);
        const pos_state: usize = @intCast(pos & lzma.posMask(self.pb));
        const state2: usize = @as(usize, self.state) * lzma.pos_states_max + pos_state;
        const old = self.state;
        enc.encodeBit(&self.probs.is_match[state2], 1);
        enc.encodeBit(&self.probs.is_rep[old], 1);
        if (index == 0) {
            enc.encodeBit(&self.probs.is_rep_g0[old], 0);
            if (len == 1) {
                assert(self.reps[0] < self.dict_size);
                assert(@as(u64, self.reps[0]) < pos);
                enc.encodeBit(&self.probs.is_rep0_long[state2], 0);
                self.state = lzma.updateShortRep(old);
                return;
            }
            enc.encodeBit(&self.probs.is_rep0_long[state2], 1);
        } else {
            enc.encodeBit(&self.probs.is_rep_g0[old], 1);
            if (index == 1) {
                enc.encodeBit(&self.probs.is_rep_g1[old], 0);
                const distance = self.reps[1];
                self.reps[1] = self.reps[0];
                self.reps[0] = distance;
            } else if (index == 2) {
                enc.encodeBit(&self.probs.is_rep_g1[old], 1);
                enc.encodeBit(&self.probs.is_rep_g2[old], 0);
                const distance = self.reps[2];
                self.reps[2] = self.reps[1];
                self.reps[1] = self.reps[0];
                self.reps[0] = distance;
            } else {
                enc.encodeBit(&self.probs.is_rep_g1[old], 1);
                enc.encodeBit(&self.probs.is_rep_g2[old], 1);
                const distance = self.reps[3];
                self.reps[3] = self.reps[2];
                self.reps[2] = self.reps[1];
                self.reps[1] = self.reps[0];
                self.reps[0] = distance;
            }
        }
        assert(self.reps[0] < self.dict_size);
        assert(@as(u64, self.reps[0]) < pos);
        encodeLen(enc, &self.probs.rep_len, pos_state, len - lzma.match_len_min);
        self.state = lzma.updateRep(old);
    }
};

/// The length coder (`CLenDecoder` in reverse): zero-based length 0..271.
fn encodeLen(
    enc: *range_enc.Encoder,
    len: *lzma.LenProbs,
    pos_state: usize,
    len0: u32,
) void {
    assert(len0 <= 271);
    if (len0 < 8) {
        enc.encodeBit(&len.choice, 0);
        enc.encodeBitTree(len.low[pos_state][0..], 3, len0);
    } else if (len0 < 16) {
        enc.encodeBit(&len.choice, 1);
        enc.encodeBit(&len.choice2, 0);
        enc.encodeBitTree(len.mid[pos_state][0..], 3, len0 - 8);
    } else {
        enc.encodeBit(&len.choice, 1);
        enc.encodeBit(&len.choice2, 1);
        enc.encodeBitTree(len.high[0..], 8, len0 - 16);
    }
}

/// The positive distance slot for a zero-based distance (`get_pos_slot`):
/// slots 0..3 are the distance itself; above that the slot is twice the
/// floor-log2 plus the next bit (`lzma-specification.txt`, "The match
/// distance decoding").
pub fn posSlot(dist0: u32) u32 {
    if (dist0 < lzma.dist_model_start) return dist0;
    const top: u32 = 31 - @clz(dist0);
    const bit_shift: u5 = @intCast(top - 1);
    return (top << 1) + ((dist0 >> bit_shift) & 1);
}

/// Encode the zero-based distance `dist0` for a match whose zero-based
/// length is `len0`: the 6-bit posSlot tree selected by `min(len0, 3)`,
/// then a reverse tree for slots 4..13, or direct bits plus the 4-bit align
/// reverse tree for slots 14 and up.
fn encodeDistance(
    enc: *range_enc.Encoder,
    probs: *lzma.Probs,
    len0: u32,
    dist0: u32,
) void {
    const len_state: usize = @intCast(@min(len0, 3));
    const slot = posSlot(dist0);
    enc.encodeBitTree(probs.pos_slot[len_state][0..], 6, slot);
    if (slot < lzma.dist_model_start) return;
    const num_direct: u5 = @intCast((slot >> 1) - 1);
    const base_dist: u32 = (2 | (slot & 1)) << num_direct;
    if (slot < lzma.dist_model_end) {
        const base: usize = @intCast(base_dist - slot);
        enc.encodeBitTreeReverse(probs.pos_decoders[base..], num_direct, dist0 - base_dist);
        return;
    }
    const mid_bits: u32 = @as(u32, num_direct) - lzma.align_bits;
    const reduced = dist0 - base_dist;
    const high = reduced >> lzma.align_bits;
    const low = reduced & ((@as(u32, 1) << lzma.align_bits) - 1);
    enc.encodeDirectBits(high, mid_bits);
    enc.encodeBitTreeReverse(probs.pos_align[0..], lzma.align_bits, low);
}

// ---------------------------------------------------------------------------
// The chunk parser.
// ---------------------------------------------------------------------------

/// What `encodeChunk` did: `complete` means every chunk byte was encoded
/// and the range encoder's five-byte finish ran (the caller checks whether
/// the compressed result is smaller than the chunk); `overflow` means the
/// range encoder's output slice filled before the chunk finished (compressed
/// cannot be smaller; fall back to an uncompressed chunk).
pub const ChunkStatus = enum { complete, overflow };

const Choice = union(enum) {
    literal,
    short_rep,
    rep: struct { index: u2, len: u32 },
    match: struct { len: u32, dist: u32 },
};

const Probe = struct {
    pos: u64,
    found: match_encode.Found,
};

fn lengthBits(len: u32) u32 {
    assert(len >= lzma.match_len_min);
    const len0 = len - lzma.match_len_min;
    if (len0 < 8) return 4;
    if (len0 < 16) return 5;
    return 10;
}

fn repIndexBits(index: u2) u32 {
    return switch (index) {
        0 => 0,
        1 => 1,
        2, 3 => 2,
    };
}

fn distanceBits(dist: u32) u32 {
    assert(dist >= 1);
    const dist0 = dist - 1;
    if (dist0 < lzma.dist_model_start) return 6;
    const slot = posSlot(dist0);
    return 6 + ((slot >> 1) - 1);
}

/// Score the candidates in `found` in approximate bits: a literal baseline
/// of 8 bits per covered byte against the match's estimated cost (flags,
/// length coder, and distance/repeat-index coder). The highest positive
/// saving wins; ties keep the earlier candidate, so repeat matches beat a
/// hash match of the same saving and a literal stays when nothing saves.
fn choose(found: match_encode.Found) Choice {
    var best: Choice = .literal;
    var best_saving: i64 = 0;
    if (found.rep_len[0] == 1) {
        // Short rep: one byte for about four flag bits.
        best = .short_rep;
        best_saving = 8 - 4;
    }
    for (0..4) |i| {
        const len = found.rep_len[i];
        if (len < lzma.match_len_min) continue;
        const cost = 4 + lengthBits(len) + repIndexBits(@intCast(i));
        const saving = @as(i64, len) * 8 - @as(i64, cost);
        if (saving > best_saving) {
            best = .{ .rep = .{ .index = @intCast(i), .len = len } };
            best_saving = saving;
        }
    }
    if (found.hash.len >= lzma.match_len_min) {
        const len = found.hash.len;
        const cost = 4 + lengthBits(len) + distanceBits(found.hash.dist);
        const saving = @as(i64, len) * 8 - @as(i64, cost);
        if (saving > best_saving) {
            best = .{ .match = .{ .len = len, .dist = found.hash.dist } };
        }
    }
    return best;
}

fn isLongMatch(choice: Choice) bool {
    return switch (choice) {
        .literal, .short_rep => false,
        .rep, .match => true,
    };
}

fn choiceLength(choice: Choice) u32 {
    return switch (choice) {
        .literal, .short_rep => 1,
        .rep => |r| r.len,
        .match => |m| m.len,
    };
}

/// Encode one chunk of `chunk_len` bytes starting at absolute stream
/// position `chunk_start` into `enc`, using the model `state` and the
/// caller-configured match finder (its window covers the history plus this
/// chunk and ends at `chunk_start + chunk_len`).
///
/// On every return path the finder is left with all positions of the chunk
/// prepared for the next chunk (`prepare(chunk_end)`). An `overflow` return
/// means the partial output in `enc.out` must be discarded and the model
/// state reset before the next LZMA chunk (LZMA2's state-reset modes).
pub fn encodeChunk(
    state: *State,
    finder: *match_encode.HashChain,
    chunk_start: u64,
    chunk_len: u32,
    enc: *range_enc.Encoder,
) ChunkStatus {
    assert(chunk_len >= 1);
    const chunk_end = chunk_start + @as(u64, chunk_len);
    assert(finder.end == chunk_end);
    finder.prepare(chunk_start);
    defer finder.prepare(chunk_end);
    var p = chunk_start;
    var cached: ?Probe = null;
    while (p < chunk_end) {
        finder.prepare(p);
        const avail: u32 = @intCast(chunk_end - p);
        var found: match_encode.Found = if (cached) |c|
            if (c.pos == p) c.found else finder.search(p, avail, state.reps)
        else
            finder.search(p, avail, state.reps);
        cached = null;
        var chosen = choose(found);
        if (isLongMatch(chosen) and choiceLength(chosen) < finder.nice_len and p + 1 < chunk_end) {
            finder.prepare(p + 1);
            const avail_next: u32 = @intCast(chunk_end - (p + 1));
            found = finder.search(p + 1, avail_next, state.reps);
            const next_choice = choose(found);
            if (isLongMatch(next_choice) and
                choiceLength(next_choice) > choiceLength(chosen))
            {
                // Lazy: a literal here lets the longer match start at p + 1.
                cached = .{ .pos = p + 1, .found = found };
                chosen = .literal;
            }
        }
        switch (chosen) {
            .literal => {
                const byte = finder.window[@intCast(p - finder.base)];
                const prev_byte: u8 = if (p == 0) 0 else blk: {
                    assert(p - 1 >= finder.base);
                    break :blk finder.window[@intCast(p - 1 - finder.base)];
                };
                var match_byte: u8 = 0;
                if (state.state >= 7) {
                    assert(state.reps[0] < state.dict_size);
                    assert(@as(u64, state.reps[0]) < p);
                    const distance = @as(u64, state.reps[0]) + 1;
                    assert(p - distance >= finder.base);
                    match_byte = finder.window[@intCast(p - distance - finder.base)];
                }
                state.encodeLiteral(enc, byte, p, prev_byte, match_byte);
                p += 1;
            },
            .short_rep => {
                state.encodeRep(enc, 0, 1, p);
                p += 1;
            },
            .rep => |r| {
                state.encodeRep(enc, r.index, r.len, p);
                p += r.len;
            },
            .match => |m| {
                state.encodeMatch(enc, m.dist - 1, m.len, p);
                p += m.len;
            },
        }
        if (enc.full()) return .overflow;
    }
    enc.finish();
    if (enc.overflow) return .overflow;
    return .complete;
}

// ---------------------------------------------------------------------------
// Tests. Spec: docs/specs/lzma-specification.txt ("Range Decoder", "The
// Literal Decoding", "The match length decoding", "The match distance
// decoding", "The main loop of decoder"). The encoder's output is decoded
// by our decoder core (`lzma.State` + `range.Decoder`), the inverse of the
// same model; these are round-trip pins, not liblzma byte pins.
// ---------------------------------------------------------------------------

const TestSink = struct {
    data: []u8,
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
};

/// Encode one chunk over `source` and decode it back through the LZMA core,
/// returning the encoded length after asserting the round-trip matches.
fn roundTrip(source: []const u8, dict_size: u32) !usize {
    const gpa = testing.allocator;
    const hash_bits: u5 = match_encode.hashBits(64 * 1024);
    const head = try gpa.alloc(u32, @as(usize, 1) << hash_bits);
    defer gpa.free(head);
    const prev = try gpa.alloc(u32, 64 * 1024);
    defer gpa.free(prev);
    const out_buf = try gpa.alloc(u8, source.len * 2 + 1024);
    defer gpa.free(out_buf);
    const decoded = try gpa.alloc(u8, source.len);
    defer gpa.free(decoded);

    var probs: lzma.Probs = undefined;
    var state: State = .init(&probs);
    state.setProperties(.{ .lc = 3, .lp = 0, .pb = 2 });
    state.dict_size = dict_size;
    state.resetState();
    var finder: match_encode.HashChain = .init(head, prev, hash_bits, .{
        .dict_size = dict_size,
        .depth = 8,
        .nice_len = 128,
    });
    finder.reset();
    finder.setWindow(source, 0);
    var enc: range_enc.Encoder = .init(out_buf);
    const status = encodeChunk(&state, &finder, 0, @intCast(source.len), &enc);
    try testing.expectEqual(ChunkStatus.complete, status);
    const csz = enc.pos;

    var dprobs: lzma.Probs = undefined;
    var dstate: lzma.State = .init(&dprobs);
    try dstate.setProperties(0x5d);
    dstate.dict_size = dict_size;
    dstate.resetState();
    var rc: range.Decoder = try .init(out_buf[0..csz]);
    var sink: TestSink = .{ .data = decoded };
    while (sink.len < source.len) {
        switch (try dstate.decodeSymbol(&rc, TestSink, &sink)) {
            .literal => |byte| sink.put(byte),
            .match => |m| {
                var i: u32 = 0;
                while (i < m.len) : (i += 1) sink.put(sink.get(m.dist0));
            },
            .eopm => return error.UnexpectedEopm,
        }
    }
    try rc.finish();
    try testing.expectEqual(source.len, sink.len);
    try testing.expectEqualSlices(u8, source, decoded);
    return csz;
}

test "lzma_encode: the distance slot formula matches the decoder's slots" {
    // lzma-specification.txt "The match distance decoding": slots 0..3 are
    // distances 0..3; slot 4 covers 4..5, 5 covers 6..7, 6 covers 8..11,
    // 7 covers 12..15, and slot 14 starts at 128.
    try testing.expectEqual(@as(u32, 0), posSlot(0));
    try testing.expectEqual(@as(u32, 3), posSlot(3));
    try testing.expectEqual(@as(u32, 4), posSlot(4));
    try testing.expectEqual(@as(u32, 4), posSlot(5));
    try testing.expectEqual(@as(u32, 5), posSlot(6));
    try testing.expectEqual(@as(u32, 5), posSlot(7));
    try testing.expectEqual(@as(u32, 6), posSlot(8));
    try testing.expectEqual(@as(u32, 6), posSlot(11));
    try testing.expectEqual(@as(u32, 7), posSlot(12));
    try testing.expectEqual(@as(u32, 14), posSlot(128));
    try testing.expectEqual(@as(u32, 15), posSlot(255));
    try testing.expectEqual(@as(u32, 16), posSlot(256));
}

test "lzma_encode: short and structured inputs round-trip through the LZMA core" {
    // Literal-only and small-match cases; the 18-byte abc probe is the
    // vector Python's raw LZMA2 produced, but the bytes here are our own
    // encoder's.
    _ = try roundTrip("a", 4096);
    _ = try roundTrip("ab", 4096);
    _ = try roundTrip("abcabcabcabcabcabc", 4096);
    _ = try roundTrip("Hello\nWorld!\n", 4096);
    const text = repeat.repeatString("the quick brown fox jumps over the lazy dog. ", 20);
    const csz = try roundTrip(text, 4096);
    try testing.expect(csz < text.len / 4);
}

test "lzma_encode: longer text and a random block round-trip" {
    // The repeated Lorem text exercises matches, reps, and the matched
    // literal path; a deterministic random block exercises the literal
    // coder and short matches.
    const lorem =
        "Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor " ++
        "incididunt ut labore et dolore magna aliqua. Ut enim ad minim veniam, quis nostrud " ++
        "exercitation ullamco laboris nisi ut aliquip ex ea commodo consequat. Duis aute " ++
        "irure dolor in reprehenderit in voluptate velit esse cillum dolore eu fugiat nulla " ++
        "pariatur. Excepteur sint occaecat cupidatat non proident, sunt in culpa qui officia " ++
        "deserunt mollit anim id est laborum.\n";
    const repeated = lorem ++ lorem ++ lorem ++ lorem ++ lorem ++ lorem ++ lorem;
    _ = try roundTrip(repeated, 64 * 1024);

    const gpa = testing.allocator;
    const random = try gpa.alloc(u8, 1024);
    defer gpa.free(random);
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const rng = prng.random();
    for (random, 0..) |*byte, i| {
        // A small alphabet keeps enough repeats for matches while staying
        // mostly literal; a byte at a time from the prng is deterministic.
        byte.* = @truncate((rng.int(u32) % 16) + i % 7);
    }
    _ = try roundTrip(random, 64 * 1024);
}

test "lzma_encode: overlapping matches and rep distances round-trip" {
    // Long runs produce overlapping matches (distance 1) and repeated
    // periods produce rep matches; both must decode byte-exact and compress
    // far below the input.
    const runs = repeat.repeatString("x", 300);
    const pairs = repeat.repeatString("ab", 150);
    const digits = repeat.repeatString("0123456789", 30);
    for ([_][]const u8{ runs, pairs, digits }) |pattern| {
        const csz = try roundTrip(pattern, 64 * 1024);
        try testing.expect(csz < pattern.len / 8);
    }
}
