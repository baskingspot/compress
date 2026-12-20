//! Shared machinery for the reference's fast fragment compressors (q0's
//! one-pass and q1's two-pass; google/brotli v1.2.1 `c/enc/compress_fragment.c`
//! and `compress_fragment_two_pass.c`): the bit-addressable fragment storage
//! with rewind/patch/raw-copy, the flat-slice match and hash helpers, the
//! fragment hash-table sizing, the meta-block header, and the arena both
//! variants share.
//!
//! Format: docs/specs/rfc7932-brotli.txt. Attribution: THIRD_PARTY.md.

const std = @import("std");
const assert = std.debug.assert;

const fastmem = @import("fastmem");

const common = @import("common.zig");
const bits_mod = @import("encode_bits.zig");
const huffman = @import("encode_huffman.zig");
const math = @import("encode_math.zig");

pub const EmitError = bits_mod.EmitError;

/// `MAX_DISTANCE = BROTLI_MAX_BACKWARD_LIMIT(18)`: the fragment classes'
/// distance ceiling, matching the forced 18-bit window floor.
pub const max_distance: usize = (1 << 18) - 16;

/// The reference's `BROTLI_WINDOW_GAP`: the margin of input bytes a copy
/// must leave so every distance fits the window bound.
pub const window_gap: usize = 16;

/// The CLI's read buffer (`tools/brotli.c`'s `kFileBufferSize`): the file
/// form hands the fast encoders one 512-KiB chunk per call, and a full read
/// does not set EOF, so a positive multiple ends with an empty final call.
pub const cli_read_buffer: usize = 1 << 19;

/// The fragment hash multiplier (`kHashMul32`).
pub const hash_mul32: u32 = 0x1E35A7BD;

/// The reference's `Hash`/`HashBytesAtOffset`: the top bits of the
/// little-endian `length`-byte prefix (left-justified) times `kHashMul32`.
///
/// `shift` is `64 - table_bits`; q0 hashes five bytes and q1 four or six.
pub fn hashBytesAtOffset(v: u64, offset: u6, shift: u6, length: u6) u32 {
    assert(offset <= 3);
    assert(length == 4 or length == 5 or length == 6);
    const shifted = (v >> @intCast(8 * @as(u6, offset))) <<
        @intCast((8 - length) * 8);
    const h = shifted *% @as(u64, hash_mul32);
    return @truncate(h >> shift);
}

/// Hash the window bytes at `position` for a match of `length` bytes
/// (`common.readInt(u64, ...)` is the reference's `BROTLI_UNALIGNED_LOAD64LE`).
pub fn hashAt(input: []const u8, position: usize, shift: u6, length: u6) u32 {
    const word = common.readInt(u64, input[position..][0..8]);
    return hashBytesAtOffset(word, 0, shift, length);
}

/// The reference's `IsMatch`: the first `length` bytes (`length` 4, 5, or
/// 6) agree. Positions are within the fragment's margins.
pub fn isMatchAt(input: []const u8, a: usize, b: usize, length: u6) bool {
    const a_word = common.readInt(u32, input[a..][0..4]);
    const b_word = common.readInt(u32, input[b..][0..4]);
    if (a_word != b_word) return false;
    if (length == 4) return true;
    if (input[a + 4] != input[b + 4]) return false;
    if (length == 5) return true;
    return input[a + 5] == input[b + 5];
}

/// The reference's `FindMatchLengthWithLimit`: the longest common prefix of
/// `input[a..]` and `input[b..]`, at most `limit` bytes.
pub fn findMatchLength(input: []const u8, a: usize, b: usize, limit: usize) usize {
    var matched: usize = 0;
    while (matched + 8 <= limit) : (matched += 8) {
        const x = common.readInt(u64, input[a + matched ..][0..8]);
        const y = common.readInt(u64, input[b + matched ..][0..8]);
        if (x != y) return matched + (@ctz(x ^ y) >> 3);
    }
    while (matched < limit and input[a + matched] == input[b + matched]) : (matched += 1) {}
    return matched;
}

/// The reference's `GetHashTable` size rule (`encode.c`): powers of two from
/// 256 up to the quality's max while below `input_size`; q0's odd-shift rule
/// then moves an even-bit size up one, so q0 tables are 2^9, 2^11, 2^13, or
/// 2^15 entries.
pub fn hashTableSize(quality: u8, input_size: usize) usize {
    const max_table: usize = if (quality == 0) 1 << 15 else 1 << 17;
    var htsize: usize = 256;
    while (htsize < max_table and htsize < input_size) htsize <<= 1;
    if (quality == 0 and (htsize & 0xAAAAA) == 0) htsize <<= 1;
    return htsize;
}

/// The table's bit width, from its power-of-two entry count.
pub fn tableBits(table_size: usize) u6 {
    assert(table_size != 0);
    assert((table_size & (table_size - 1)) == 0);
    return @intCast(math.log2FloorNonZero(table_size));
}

/// Zero the table prefix the caller sized for this fragment call
/// (`GetHashTable`'s `memset`).
pub fn zeroTable(table: []u32, table_size: usize) void {
    assert(table.len >= table_size);
    fastmem.set(u32, table[0..table_size], 0);
}

/// The fragment compressors' bit storage. It reproduces the reference's
/// `BrotliWriteBits`/`RewindBitPosition`/`UpdateBits` surface over a caller
/// slice (or counting only): writes set the addressed bits, a rewind keeps
/// only the low bits of the byte at the target and drops everything after,
/// the 20-bit patch updates an earlier meta-block's MLEN, and raw copies
/// write uncompressed payload bytes at an aligned position. Slice writes at
/// or beyond the slice's length are dropped, so a sizing pass fixes the
/// stream's exact length before the writing pass touches `target`.
pub const Storage = struct {
    counting_mode: bool,
    target: []u8,
    /// Relative bit position in the current storage address space.
    pos: usize,

    /// A counting storage: no bytes, the same bit arithmetic.
    pub fn counting() Storage {
        return .{ .counting_mode = true, .target = &.{}, .pos = 0 };
    }

    /// A slice storage over `target` at bit position zero.
    pub fn over(target: []u8) Storage {
        return .{ .counting_mode = false, .target = target, .pos = 0 };
    }

    /// §1.5.1's write: `n` bits of `value`, least significant first. The
    /// method shape matches `BitWriter.writeBits`, so the tree emitters are
    /// shared between the fragment and ring encoders.
    pub fn writeBits(self: *Storage, value: u64, n: u6) EmitError!void {
        assert(n <= 56);
        assert(n == 0 or (value >> @intCast(n)) == 0);
        if (self.counting_mode) {
            self.pos += n;
            return;
        }
        var remaining: u6 = n;
        var value_shifted = value;
        var byte_index = self.pos >> 3;
        var bit: u6 = @intCast(self.pos & 7);
        while (remaining != 0) {
            const take: u6 = @min(remaining, 8 - bit);
            const small_mask: u16 = (@as(u16, 1) << @intCast(take)) - 1;
            const mask: u8 = @as(u8, @truncate(small_mask)) << @intCast(bit);
            const bits_out: u8 = @as(u8, @truncate(value_shifted & small_mask)) << @intCast(bit);
            if (byte_index < self.target.len) {
                self.target[byte_index] = (self.target[byte_index] & ~mask) | bits_out;
            }
            value_shifted >>= @intCast(take);
            remaining -= take;
            self.pos += take;
            byte_index += 1;
            bit = 0;
        }
    }

    /// §9.2's zero fill: set the padding bits to zero up to the next byte.
    pub fn byteAlign(self: *Storage) EmitError!void {
        const pad: u6 = @intCast((8 - (self.pos & 7)) & 7);
        if (pad != 0) try self.writeBits(0, pad);
    }

    /// The reference's `RewindBitPosition`: return to an earlier bit
    /// position, keeping only the low bits of the byte at that position.
    pub fn rewind(self: *Storage, new_pos: usize) void {
        assert(new_pos <= self.pos);
        if (!self.counting_mode) {
            const byte_index = new_pos >> 3;
            const bitpos: u3 = @intCast(new_pos & 7);
            if (byte_index < self.target.len) {
                const mask: u8 = @intCast((@as(u16, 1) << bitpos) - 1);
                self.target[byte_index] &= mask;
            }
        }
        self.pos = new_pos;
    }

    /// The reference's `UpdateBits`: overwrite `n_bits` of `value` at bit
    /// position `at`, preserving the surrounding bits.
    pub fn patchBits(self: *Storage, n_bits: u6, value: u32, at: usize) void {
        if (self.counting_mode) return;
        var i: u6 = 0;
        while (i < n_bits) : (i += 1) {
            const p = at + i;
            const byte_index = p >> 3;
            if (byte_index >= self.target.len) continue;
            const mask: u8 = @as(u8, 1) << @intCast(p & 7);
            if (((value >> @intCast(i)) & 1) != 0) {
                self.target[byte_index] |= mask;
            } else {
                self.target[byte_index] &= ~mask;
            }
        }
    }

    /// An uncompressed meta-block's payload: raw bytes at a byte-aligned
    /// position, with the following byte zeroed (the reference's
    /// `storage[*storage_ix >> 3] = 0`).
    pub fn writeRaw(self: *Storage, bytes: []const u8) void {
        assert((self.pos & 7) == 0);
        if (!self.counting_mode) {
            const index = self.pos >> 3;
            if (index < self.target.len) {
                const n = @min(bytes.len, self.target.len - index);
                fastmem.copy(u8, self.target[index..][0..n], bytes[0..n]);
            }
        }
        self.pos += bytes.len * 8;
        if (!self.counting_mode) {
            const next = self.pos >> 3;
            if (next < self.target.len) self.target[next] = 0;
        }
    }
};

/// The shared fragment arena: the q0 one-pass arena's fields plus the q1
/// two-pass arena's, which are a subset in different arrangement. Both fit
/// in a fixed struct; the `Writer` overlays it on its `scratch` region and
/// the one-shot keeps one on the stack.
pub const FragmentArena = struct {
    lit_histo: [256]u32,
    lit_depth: [256]u8,
    lit_bits: [256]u16,
    cmd_histo: [128]u32,
    cmd_depth: [128]u8,
    cmd_bits: [128]u16,
    cmd_code: [512]u8,
    cmd_code_numbits: u32,
    tree: [2 * 256 + 1]huffman.Node,
    histogram: [256]u32,
    tmp_depth: [704]u8,
    tmp_bits: [64]u16,
    emit: huffman.EmitScratch,
};

/// §9.2 — the fragment compressors' meta-block header: ISLAST 0, MNIBBLES
/// and MLEN, ISUNCOMPRESSED. (The last-data flag is written by the caller's
/// wrapper or the final empty meta-block.)
pub fn storeMetaBlockHeader(storage: *Storage, len: usize, is_uncompressed: bool) void {
    const mlen = bits_mod.encodeMlen(len);
    storage.writeBits(0, 1) catch unreachable;
    storage.writeBits(mlen.nibbles, 2) catch unreachable;
    storage.writeBits(mlen.bits, mlen.nbits) catch unreachable;
    storage.writeBits(@intFromBool(is_uncompressed), 1) catch unreachable;
}

/// §9.2 — `EmitUncompressedMetaBlock`'s body: the header, byte alignment,
/// and the raw bytes. The caller has already rewound when the reference's
/// rewind form applies.
pub fn storeUncompressedMetaBlock(storage: *Storage, bytes: []const u8) void {
    storeMetaBlockHeader(storage, bytes.len, true);
    storage.byteAlign() catch unreachable;
    storage.writeRaw(bytes);
}
