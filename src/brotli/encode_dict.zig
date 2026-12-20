//! The reference encoder's fast static-dictionary search (RFC 7932 §8): the
//! `Hash14`-keyed one-bucket table (`dictionary_hash.h`, shallow form) and
//! its cutoff-transform match test. The table is generated from the shipped
//! dictionary by `scripts/brotli_encoder_dict_gen.py` and matches
//! google/brotli v1.2.1 `c/enc/dictionary_hash_inc.h` byte for byte.
//!
//! Used by q2's `H2` hasher; q0/q1/q3 never search the dictionary.
//!
//! Format: docs/specs/rfc7932-brotli.txt. Attribution: THIRD_PARTY.md.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const fixtures = @import("fixtures");

const common = @import("common.zig");
const dictionary = @import("dictionary.zig");
const data = @import("dictionary_data.zig");
const generated = @import("encode_dict_data.zig");
const math = @import("encode_math.zig");

/// The reference's `kCutoffTransformsCount`: the number of trailing-byte
/// omission transforms the fast lookup can express.
pub const cutoff_transforms_count: usize = 10;

/// The reference's `kCutoffTransforms`: transform ids 0, 12, 27, 23, 42,
/// 63, 56, 48, 59, 64 packed as six-bit fields after each cut's `cut << 2`
/// base (`hash.h`).
const cutoff_transforms_mask: u64 = 0x071B520A_DA2D3200;

/// The generated dense table: 32,768 little-endian `u16` word indices then
/// 32,768 `u8` word lengths (zero length = empty bucket).
const table_blob = fixtures.encode_dict_bin;

/// The lookup throttle state: the reference's `HasherCommon` counters,
/// stream-scoped.
pub const Counters = struct {
    lookups: usize,
    matches: usize,

    /// Both counters at zero, the stream's starting throttle state.
    pub const zero: Counters = .{ .lookups = 0, .matches = 0 };
};

/// The reference's `HasherSearchResult`: the best candidate found so far.
pub const SearchResult = struct {
    len: usize,
    distance: usize,
    score: u64,
    /// The dictionary word's length minus the produced length (zero for a
    /// window match).
    len_code_delta: i32,
};

comptime {
    if (table_blob.len != generated.blob_len) {
        @compileError("encode_dict fixture does not match the generated blob length");
    }
}

/// The reference's `Hash14`: the top 14 bits of the little-endian four-byte
/// prefix times `kHashMul32`.
fn hash14(bytes: []const u8, mask: usize, position: usize) u32 {
    const word = common.readInt(u32, bytes[position & mask ..][0..4]);
    return (word *% 0x1E35A7BD) >> (32 - 14);
}

/// The reference's `TestStaticDictionaryItem`: test one table entry's word
/// against the input at `position`, with the cutoff transforms; updates
/// `out` when the score beats it.
fn testStaticDictionaryItem(
    len: usize,
    word_idx: usize,
    bytes: []const u8,
    mask: usize,
    position: usize,
    max_length: usize,
    max_backward: usize,
    max_distance: usize,
    out: *SearchResult,
) bool {
    if (len > max_length) return false;
    const offset = @as(usize, dictionary_offsets[len]) + len * word_idx;
    assert(offset + len <= dictionary.words.len);
    const word = dictionary.words[offset..][0..len];
    var matchlen: usize = 0;
    while (matchlen < len) : (matchlen += 1) {
        if (bytes[(position + matchlen) & mask] != word[matchlen]) break;
    }
    if (matchlen + cutoff_transforms_count <= len or matchlen == 0) return false;
    const cut = len - matchlen;
    assert(cut < cutoff_transforms_count);
    const shift: u6 = @intCast(cut * 6);
    const transform_id = (cut << 2) +
        @as(usize, @intCast((cutoff_transforms_mask >> shift) & 0x3F));
    const backward = max_backward + 1 + word_idx +
        (transform_id << @intCast(data.ndbits[len]));
    if (backward > max_distance) return false;
    const score = math.backwardReferenceScore(matchlen, backward);
    if (score < out.score) return false;
    out.len = matchlen;
    out.len_code_delta = @as(i32, @intCast(len)) - @as(i32, @intCast(matchlen));
    out.distance = backward;
    out.score = score;
    return true;
}

/// §8's DOFFSET[0..24]: the byte offset of each word length's sequence in
/// DICT (`DOFFSET[length + 1] = DOFFSET[length] + length * NWORDS[length]`).
const dictionary_offsets: [25]u32 = blk: {
    var offsets: [25]u32 = @splat(0);
    for (0..24) |length| {
        const nwords: u32 = if (length < 4) 0 else @as(u32, 1) << data.ndbits[length];
        offsets[length + 1] = offsets[length] + @as(u32, @intCast(length)) * nwords;
    }
    break :blk offsets;
};

/// The reference's `SearchInStaticDictionary` in its shallow form (one
/// bucket per `Hash14`, the `len >= 8` bucket), called by `H2` when no
/// window match improved the score. Updates `out` and the throttle counters
/// exactly as the reference does.
pub fn searchShallow(
    bytes: []const u8,
    mask: usize,
    position: usize,
    max_length: usize,
    max_backward: usize,
    max_distance: usize,
    counters: *Counters,
    out: *SearchResult,
) void {
    if (counters.matches < (counters.lookups >> 7)) return;
    const key = hash14(bytes, mask, position) << 1;
    counters.lookups += 1;
    const key_index: usize = key;
    const len = table_blob[generated.lengths_offset + key_index];
    if (len == 0) return;
    const word_off = generated.words_offset + key_index * 2;
    const word_idx = common.readInt(u16, table_blob[word_off..][0..2]);
    const matched = testStaticDictionaryItem(
        len,
        word_idx,
        bytes,
        mask,
        position,
        max_length,
        max_backward,
        max_distance,
        out,
    );
    if (matched) counters.matches += 1;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "the generated fast dictionary table matches the reference CRC-32" {
    // Google brotli v1.2.1 c/enc/dictionary_hash_inc.h's words and lengths,
    // packed by scripts/brotli_encoder_dict_gen.py.
    const crc = std.hash.crc.@"CRC-32/ISO-HDLC".hash(table_blob);
    try testing.expectEqual(generated.table_crc32, crc);
    try testing.expectEqual(@as(usize, 32768 * 3), table_blob.len);
}

test "the cutoff transform mask encodes the RFC's cut-off ids" {
    // hash.h's kCutoffTransforms decodes to Appendix B's cutOffTransforms.
    for (data.cut_off_transforms, 0..) |want, cut| {
        const shift: u6 = @intCast(cut * 6);
        const id = (cut << 2) +
            @as(usize, @intCast((cutoff_transforms_mask >> shift) & 0x3F));
        try testing.expectEqual(@as(usize, want), id);
    }
}
