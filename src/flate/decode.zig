//! Raw DEFLATE (RFC 1951) decoder. `decompress` inflates one stream from a
//! slice into a caller-owned buffer with no heap allocation, and returns an
//! error for every malformed stream.
//!
//! Matches are decoded in place into `target`, which is also the history, so a
//! distance before the start of the history is `error.InvalidMatch`
//! (`§3.2.3`): with a preset dictionary the history starts at the dictionary's
//! first byte, and `history` is the caller's slice of it (`§3.2.3`'s "a
//! distance can refer to that part of the output stream anyway" — the
//! dictionary is that part, fed in before the stream). The streaming `Reader`
//! shares the rest of this file: the canonical Huffman tables
//! (`HuffmanDecoder`, the fixed tables), the dynamic-header parser, the length
//! and distance code tables, and `copyMatch`.
//!
//! Bit order is the format's main trap (`§3.1.1`). Huffman codes are read
//! MSB-of-code first (a code's wire bits are the low bits of its table index);
//! everything else, including the 3 header bits, extra bits, and LEN/NLEN, is
//! read LSB-of-value first. `§3.2.5`'s "most-significant bit first" sentence
//! for extra bits describes the numeral, not the wire order.
//!
//! Format: docs/specs/rfc1951-deflate.txt
//! Lineage: the two-level decode table (a primary table plus a chained chase
//! for longer codes) follows zlib's `doc/algorithm.txt` and Zig's
//! `std.compress.flate.Decompress`, reimplemented here; see THIRD_PARTY.md.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const fastmem = @import("fastmem");

const common = @import("common.zig");
const readInt = common.readInt;
const fast_decode = @import("fast_decode.zig");

/// Why a stream failed to decode. `decompress` returns these directly. The
/// streaming `Reader` reports `error.ReadFailed` through the `Io.Reader`
/// interface and records the specific error in `Reader.err`.
pub const DecompressError = error{
    /// `decompress` only: `target` cannot hold the decoded output.
    BufferTooSmall,
    /// Input ended before the final block completed.
    Truncated,
    /// BTYPE = 11 is "reserved (error)" (`§3.2.3`).
    InvalidBlockType,
    /// NLEN != one's complement of LEN (`§3.2.4`).
    WrongStoredBlockNlen,
    /// A malformed dynamic header (`§3.2.7`): HLIT above 286, HDIST above 30,
    /// a repeat code with nothing to repeat or running past the lengths, or an
    /// empty precode tree.
    InvalidDynamicBlockHeader,
    /// Kraft sum > 1 (`§3.2.2`).
    OversubscribedHuffmanTree,
    /// Kraft sum < 1, beyond the single-1-bit-code case (`§3.2.7`).
    IncompleteHuffmanTree,
    /// A literal/length tree with no code for 256 (`§3.2.7`).
    MissingEndOfBlockCode,
    /// A code that decodes to no legal symbol: the unused code of a one-code
    /// tree, or a reserved symbol (length symbols 286-287, distance codes
    /// 30-31).
    InvalidCode,
    /// A distance before the start of the history (`§3.2.3`): past the
    /// dictionary's first byte (when one is supplied), then past the output's.
    InvalidMatch,
};

/// The errors `build` can return (`§3.2.2`'s Kraft rule, `§3.2.7`'s header
/// rules): a subset of `DecompressError`, narrow enough that both the one-shot
/// decoder and the streaming `Reader` can fold it into their own error sets.
pub const TreeError = error{
    OversubscribedHuffmanTree,
    IncompleteHuffmanTree,
    MissingEndOfBlockCode,
    InvalidDynamicBlockHeader,
};

/// `§3.2.7` — the order the precode code lengths are transmitted in. The
/// scrambled order keeps the common precode lengths early, so HCLEN can be
/// small.
const codegen_order = [19]u5{ 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 };

/// `§3.2.5` — the longest match a length symbol can declare (length code 285
/// is 258). The streaming `Reader` keeps this much room free in its window
/// before decoding a symbol, and the encoder splits longer matches at it.
pub const max_match_len: usize = 258;

/// `§3.2.5` — the format's maximum backward match reach: distance code 29's
/// 32768. The encoder's window is this much history followed by the block, so
/// the cap is structural there; here it is the window a preset dictionary is
/// cut to (a longer one contributes only its last 32 KiB).
pub const history_len: usize = 32768;

/// `§3.2.5` — length code 257-285 bases (index = code - 257). The encoder reads
/// this and the other three code tables (encode.zig aliases them), so both
/// sides share one spelling of the RFC's tables.
pub const length_base = [29]u16{
    3,  4,  5,  6,  7,  8,  9,  10, 11,  13,  15,  17,  19,  23,  27,
    31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258,
};

/// `§3.2.5` — length extra-bit counts (index = code - 257). Code 285 carries
/// zero extra bits: 258 is its only value.
pub const length_extra = [29]u5{
    0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
    3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0,
};

/// `§3.2.5` — distance code 0-29 bases.
pub const distance_base = [30]u16{
    1,    2,    3,    4,    5,    7,    9,    13,    17,    25,
    33,   49,   65,   97,   129,  193,  257,  385,   513,   769,
    1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577,
};

/// `§3.2.5` — distance extra-bit counts.
pub const distance_extra = [30]u5{
    0, 0, 0,  0,  1,  1,  2,  2,  3,  3,  4, 4, 5, 5, 6, 6, 7, 7, 8, 8,
    9, 9, 10, 10, 11, 11, 12, 12, 13, 13,
};

/// The widest value `peek` may be asked for: the reader buffers 64 bits and
/// refills at 56, so any narrower peek is exact whenever the bits exist.
const max_peek_bits: u6 = 56;

/// Bit reader over `source`, LSB-first (`§3.1.1`): the first bit read is bit 0
/// of the next byte, a 9th bit spills into bit 0 of the byte after.
///
/// `bit_pos` is the source of truth for availability. `peek` can read zeros
/// past the end of the input; `take` is the gate that turns that into
/// `error.Truncated`, so a truncated stream can never decode a symbol out of
/// padding.
const BitReader = struct {
    /// The error set of this bit source: the whole decode set. The generic
    /// decode helpers return `Bits.ErrorSet`, and the streaming `Reader`'s bit
    /// source supplies a wider one (reading its input can fail).
    pub const ErrorSet = DecompressError;

    source: []const u8,
    /// Next source byte not yet loaded into `bits`.
    next_byte: usize,
    /// Unconsumed bits, LSB first: bit 0 is the next bit on the wire.
    bits: u64,
    /// Valid bits in `bits` (0-64).
    bit_count: u7,
    /// Absolute bit offset of the next unconsumed bit. 64-bit so the position
    /// arithmetic cannot overflow a 32-bit `usize` on a large input.
    bit_pos: u64,

    fn init(source: []const u8) BitReader {
        return .{ .source = source, .next_byte = 0, .bits = 0, .bit_count = 0, .bit_pos = 0 };
    }

    /// Bits of `source` not yet consumed.
    fn availableBits(self: *const BitReader) u64 {
        return @as(u64, self.source.len) * 8 - self.bit_pos;
    }

    /// Load whole bytes while the buffer has room. Afterwards `bits` holds
    /// `min(available, 64)` bits, so any `peek` of at most 56 bits is exact
    /// whenever that many bits remain.
    fn refill(self: *BitReader) void {
        while (self.bit_count <= max_peek_bits and self.next_byte < self.source.len) {
            self.bits |= @as(u64, self.source[self.next_byte]) << @intCast(self.bit_count);
            self.next_byte += 1;
            self.bit_count += 8;
        }
    }

    /// The next `n` bits, LSB-of-value first, refilling first. Bits past the
    /// end of the input read as zero; the caller must `take` before trusting
    /// them. Fallible only so the streaming `Reader`'s bit source — an input
    /// `Io.Reader`, which can fail — shares this machinery with the slice.
    fn peek(self: *BitReader, n: u6) DecompressError!u64 {
        assert(n <= max_peek_bits);
        self.refill();
        return self.bits & ((@as(u64, 1) << n) - 1);
    }

    /// Consume `n` bits. `error.Truncated` when the input ends first.
    fn take(self: *BitReader, n: u6) DecompressError!u64 {
        if (self.availableBits() < n) return error.Truncated;
        const value = try self.peek(n);
        self.bits >>= n;
        self.bit_count -= n;
        self.bit_pos += n;
        return value;
    }

    /// Skip to the next byte boundary: "any bits of input up to the next byte
    /// boundary are ignored" (`§3.2.4`). A decoder must not require the
    /// skipped bits to be zero.
    fn alignToByte(self: *BitReader) DecompressError!void {
        const skip: u6 = @intCast((8 - (self.bit_pos & 7)) & 7);
        if (skip != 0) _ = try self.take(skip);
        self.rebase();
    }

    /// Discard lookahead after a direct read from `source`. A stored block
    /// ends on a byte boundary, but a batch of Huffman symbols need not.
    fn rebase(self: *BitReader) void {
        self.next_byte = @intCast(self.bit_pos / 8);
        self.bits = 0;
        self.bit_count = 0;
        const offset: u3 = @truncate(self.bit_pos);
        if (offset != 0) {
            self.bits = self.source[self.next_byte] >> offset;
            self.bit_count = 8 - @as(u7, offset);
            self.next_byte += 1;
        }
    }
};

/// Decoder-table kinds: the alphabet decides which structural rules apply.
pub const TreeKind = enum {
    /// Literal/length alphabet (0-285). Must be able to code 256 — without an
    /// end-of-block code no block can ever terminate (`§3.2.7`).
    literal_length,
    /// Distance alphabet (0-29). Zero codes ("the data is all literals") and a
    /// single 1-bit code are both legal (`§3.2.7`).
    distance,
    /// The 19-symbol precode alphabet. An empty precode tree cannot decode the
    /// lengths that must follow, so it is a malformed header.
    precode,
};

/// Canonical Huffman decode table (`§3.2.2`) for an alphabet of `alphabet_size`
/// symbols with codes up to `max_bits` long: a `lookup_bits`-wide primary table
/// plus a chained chase for longer codes. `kind` selects which structural rules
/// `build` enforces.
///
/// A code's wire bits are read MSB-of-code first (`§3.1.1`), so bit 0 of a
/// table index is the first bit on the wire and the index's low `len` bits are
/// the code. The low 16 bits of `lookup[i]` pack `(symbol << 4) | code_len`;
/// `code_len == 0` marks a primary slot whose codes are all longer than
/// `lookup_bits` (the chain head is in the same field), and 0xFFFF marks a
/// slot no code matches (`error.InvalidCode`). The literal/length and
/// distance tables' entries are 32 bits, with what a decoder needs beyond
/// the symbol packed beside it (`fast`), so one load decodes a whole
/// symbol.
///
/// Public because the streaming `Reader` builds the same tables and decodes
/// through the same code: the two layers differ in where the bits come from and
/// where the output goes, not in the tree machinery.
pub fn HuffmanDecoder(
    comptime alphabet_size: usize,
    comptime max_bits: u5,
    comptime lookup_bits: u5,
    comptime kind: TreeKind,
) type {
    const table_size = 1 << lookup_bits;
    const lookup_mask: u16 = table_size - 1;
    const chain_end: u16 = 0xFFFF;
    const Entry = if (kind == .precode) u16 else u32;
    // The symbol field's width: a distance entry keeps its total bit count
    // above a 5-bit symbol.
    const symbol_mask: u16 = if (kind == .distance) 0x1F else 0xFFF;
    const invalid: Entry = 0xFFFF | fast.exceptional(kind);
    const words = (alphabet_size + 63) / 64;

    return struct {
        const Self = @This();

        const Chain = struct {
            /// The code's wire bits (first bit on the wire in bit 0).
            wire: u16,
            len: u5,
            /// Next symbol index sharing this primary slot, or `chain_end`.
            next: u16,
        };

        // Undefined until `build`: construction is always followed by `build`
        // (the fixed tables at comptime, dynamic tables per block), and `build`
        // rewrites `lookup` in full. `chain` entries for symbols with code
        // length 0 are never read: `decode` chases only symbols a build
        // linked into a chain head. An `@splat` default here would be a second
        // full fill per build, through the scalar compiler-rt memset on
        // aarch64.
        lookup: [table_size]Entry = undefined,
        chain: [alphabet_size]Chain = undefined,

        /// Build the table from `lens`: the code length of each symbol, in
        /// symbol order, with 0 meaning the symbol does not occur (`§3.2.7`).
        /// Returns `error.OversubscribedHuffmanTree` for a set that over-fills
        /// the code space, `error.IncompleteHuffmanTree` for one that leaves
        /// code space unused (a single 1-bit code is allowed),
        /// `error.MissingEndOfBlockCode` for a literal/length set with no code
        /// for 256, and `error.InvalidDynamicBlockHeader` for an empty precode
        /// set. A distance set can be empty.
        pub fn build(self: *Self, lens: []const u4) TreeError!void {
            assert(lens.len <= alphabet_size);
            assert(kind != .literal_length or lens.len > 256);

            // Each length's symbols as bit masks, 64 symbols to a word, one
            // vector compare per length and word. The masks give the counts,
            // and walking a length's bits visits its symbols in canonical
            // order (`§3.2.2`), so no sort is needed. Counting and sorting
            // symbol by symbol chained every step through a counter in
            // memory, which cost more than filling the table.
            var padded: [words * 64]u8 = @splat(0);
            for (padded[0..lens.len], lens) |*p, len| p.* = len;
            var masks: [max_bits + 1][words]u64 = undefined;
            var count: [16]u16 = @splat(0);
            for (1..max_bits + 1) |len| {
                for (&masks[len], 0..) |*mask_word, w| {
                    const v: @Vector(64, u8) = padded[w * 64 ..][0..64].*;
                    const m: u64 = @bitCast(v == @as(@Vector(64, u8), @splat(@intCast(len))));
                    mask_word.* = m;
                    count[len] += @popCount(m);
                }
            }
            try checkCounts(kind, &count, lens);

            // The primary table a length at a time: the first 2^len slots
            // hold every code up to `len` bits, so doubling them repeats the
            // shorter codes across the next length's slots, and each code of
            // that length then takes one slot. Slots no short code fills
            // stay `invalid`: those of long codes, and the rest of an
            // incomplete code. `code` is the next canonical numeral (RFC
            // 1951 §3.2.2, step 2): one past the last code, doubled per
            // length.
            self.lookup[0] = invalid;
            self.lookup[1] = invalid;
            var code: u16 = 0;
            for (1..lookup_bits + 1) |len| {
                const half = @as(usize, 1) << @intCast(len - 1);
                if (len > 1) {
                    if (@inComptime()) {
                        for (0..half) |i| self.lookup[half + i] = self.lookup[i];
                    } else {
                        fastmem.copy(Entry, self.lookup[half..][0..half], self.lookup[0..half]);
                    }
                }
                code <<= 1;
                const l: u4 = @intCast(len);
                for (masks[len], 0..) |mask_word, w| {
                    var m = mask_word;
                    while (m != 0) : (m &= m - 1) {
                        const symbol: u16 = @intCast(w * 64 + @ctz(m));
                        self.lookup[wireBits(code, l)] = fast.entry(kind, symbol, l);
                        code += 1;
                    }
                }
            }

            // Long codes, chained from their primary slot.
            for (lookup_bits + 1..max_bits + 1) |len| {
                code <<= 1;
                const l: u4 = @intCast(len);
                for (masks[len], 0..) |mask_word, w| {
                    var m = mask_word;
                    while (m != 0) : (m &= m - 1) {
                        const symbol: u16 = @intCast(w * 64 + @ctz(m));
                        const wire = wireBits(code, l);
                        code += 1;
                        const index = wire & lookup_mask;
                        const head: u16 = @truncate(self.lookup[index]);
                        const next = if (head == 0xFFFF) chain_end else (head >> 4) & symbol_mask;
                        self.chain[symbol] = .{ .wire = wire, .len = l, .next = next };
                        self.lookup[index] = symbol << 4 | fast.exceptional(kind);
                    }
                }
            }
        }

        /// Decode one symbol: peek `max_bits`, resolve the code, and consume
        /// its length. `error.InvalidCode` for a bit pattern no code matches.
        /// `Bits` is the bit source, spelled out by the caller: a type with
        /// `peek`, `take`, and an `ErrorSet`, such as this file's `BitReader`
        /// over a slice, the streaming `Reader`'s over its input (whose reads
        /// can fail), or the reference bit source in the fuzz tests.
        pub fn decode(self: *const Self, comptime Bits: type, br: *Bits) Bits.ErrorSet!u16 {
            // The primary table is indexed by the next `lookup_bits` bits,
            // which is exactly the code for codes no longer than that.
            const peeked = try br.peek(max_bits);
            const entry: u16 = @truncate(self.lookup[@intCast(peeked & lookup_mask)]);
            if (entry == 0xFFFF) return error.InvalidCode;
            if ((entry & 0xF) != 0) {
                _ = try br.take(@intCast(entry & 0xF));
                return (entry >> 4) & symbol_mask;
            }
            var symbol = (entry >> 4) & symbol_mask;
            while (symbol != chain_end) {
                const node = self.chain[symbol];
                if ((peeked & ((@as(u64, 1) << node.len) - 1)) == node.wire) {
                    _ = try br.take(node.len);
                    return symbol;
                }
                symbol = node.next;
            }
            return error.InvalidCode;
        }

        /// The primary table's index mask: `lookup[peeked & mask]` is the
        /// entry for every code no longer than `lookup_bits`, and has a
        /// zero `code_len` otherwise.
        pub const mask = lookup_mask;

        /// The symbol and code length whose code starts `peeked`, which
        /// holds at least `max_bits` valid bits, or null for a bit pattern
        /// no code matches. The fast path uses this when the primary entry
        /// is not a whole code.
        pub fn resolve(self: *const Self, peeked: u64) ?Resolved {
            const entry: u16 = @truncate(self.lookup[@intCast(peeked & lookup_mask)]);
            if (entry == 0xFFFF) return null;
            if ((entry & 0xF) != 0) {
                return .{ .symbol = (entry >> 4) & symbol_mask, .len = @intCast(entry & 0xF) };
            }
            var symbol = (entry >> 4) & symbol_mask;
            while (symbol != chain_end) {
                const node = self.chain[symbol];
                if ((peeked & ((@as(u64, 1) << node.len) - 1)) == node.wire) {
                    return .{ .symbol = symbol, .len = node.len };
                }
                symbol = node.next;
            }
            return null;
        }
    };
}

/// A decoded Huffman symbol and the length of its code.
pub const Resolved = struct { symbol: u16, len: u6 };

/// The 32-bit entries of the literal/length and distance tables. The low 16
/// bits are `HuffmanDecoder`'s `(symbol << 4) | code_len` (with, in a
/// distance entry, the total bit count above the symbol); the rest saves a
/// decoder the per-symbol table lookups:
///
///   - literal/length: bit 31 (`literal`) for symbols 0-255, whose value is
///     bits 4-11; bit 30 (`exceptional`) for the end-of-block code, the
///     reserved symbols 286-287, a slot of longer codes, and a slot no code
///     matches; otherwise a length, with its code and extra bits' total in
///     bits 16-20 and its base in bits 21-29;
///   - distance: bit 31 (`exceptional`) for codes 30-31 and the two kinds of
///     slot; otherwise the code and extra bits' total in bits 9-13 and the
///     base in bits 16-30.
///
/// A length or distance is `base + (bits & mask(total)) >> code_len`.
pub const fast = struct {
    pub const literal: u32 = 1 << 31;

    pub fn exceptional(comptime kind: TreeKind) if (kind == .precode) u16 else u32 {
        return switch (kind) {
            .literal_length => 1 << 30,
            .distance => 1 << 31,
            .precode => 0,
        };
    }

    /// The entry for a code of `len` bits for `symbol`.
    pub fn entry(comptime kind: TreeKind, symbol: u16, len: u4) if (kind == .precode) u16 else u32 {
        const low = symbol << 4 | len;
        switch (kind) {
            .precode => return low,
            .literal_length => {
                if (symbol < 256) return literal | low;
                if (symbol == 256 or symbol > 285) return exceptional(kind) | low;
                const i = symbol - 257;
                const total: u32 = @as(u32, len) + length_extra[i];
                return @as(u32, length_base[i]) << 21 | total << 16 | low;
            },
            .distance => {
                if (symbol > 29) return exceptional(kind) | low;
                const total: u32 = @as(u32, len) + distance_extra[symbol];
                return @as(u32, distance_base[symbol]) << 16 | total << 9 | low;
            },
        }
    }
};

/// The code's wire value: `code` is the canonical numeral (`§3.2.2`), whose
/// MSB is transmitted first, so the low `len` bits of the result are the code
/// in transmission order.
fn wireBits(code: u16, len: u5) u16 {
    return @bitReverse(code) >> @intCast(16 - @as(u6, len));
}

/// Reject the code-length sets a decoder must not accept, given `count`, the
/// number of codes of each length, and `lens`:
///
///   - oversubscribed sets (Kraft sum > 1, implied by `§3.2.2`);
///   - incomplete sets, unless the only code is a single 1-bit code (`§3.2.7`;
///     zlib's `inftrees.c`, Go's `huffmanDecoder.init`, and std's
///     `checkCompleteness` make the same exception);
///   - a literal/length set with no code for 256, and an empty precode set.
///
/// An empty distance set is legal: "the data is all literals" (`§3.2.7`).
fn checkCounts(comptime kind: TreeKind, count: *const [16]u16, lens: []const u4) TreeError!void {
    // "left" is the number of code slots left after each length; one possible
    // code of zero length starts it.
    var left: u32 = 1;
    var max: u4 = 0;
    for (1..16) |len| {
        left <<= 1;
        if (count[len] > left) return error.OversubscribedHuffmanTree;
        left -= count[len];
        if (count[len] != 0) max = @intCast(len);
    }
    if (max == 0) return switch (kind) {
        .distance => {}, // §3.2.7: zero distance codes, "the data is all literals"
        .literal_length => error.MissingEndOfBlockCode,
        .precode => error.InvalidDynamicBlockHeader,
    };
    if (left > 0 and !(max == 1 and count[1] == 1)) return error.IncompleteHuffmanTree;
    if (kind == .literal_length and lens[256] == 0) return error.MissingEndOfBlockCode;
}

/// Decode table for the literal/length alphabet: 288 symbols, codes up to 15
/// bits, a 10-bit primary table. Symbols 286-287 are reserved (`§3.2.6`) and
/// callers reject them.
pub const LitDecoder = HuffmanDecoder(288, 15, 11, .literal_length);
/// Decode table for the distance alphabet: 32 symbols, codes up to 15 bits, a
/// 9-bit primary table. Codes 30-31 are reserved (`§3.2.6`) and callers reject
/// them.
pub const DistDecoder = HuffmanDecoder(32, 15, 9, .distance);
/// Decode table for a dynamic header's code-length (precode) alphabet: 19
/// symbols, codes up to 7 bits, a 7-bit primary table.
pub const PrecodeDecoder = HuffmanDecoder(19, 7, 7, .precode);

/// `§3.2.6` — the fixed literal/length code lengths. Values 286-287 "will
/// never actually occur in the compressed data, but participate in the code
/// construction", so they are part of the table (and rejected at decode).
const fixed_literal_lens: [288]u4 = blk: {
    var lens: [288]u4 = undefined;
    for (0..144) |i| lens[i] = 8;
    for (144..256) |i| lens[i] = 9;
    for (256..280) |i| lens[i] = 7;
    for (280..288) |i| lens[i] = 8;
    break :blk lens;
};

/// `§3.2.6` — distance codes 0-31 are fixed 5-bit codes; 30-31 "will never
/// actually occur in the compressed data".
const fixed_distance_lens: [32]u4 = @splat(5);

/// `§3.2.6` — the fixed tables, built once at compile time. Building the
/// literal table with all 288 lengths is what makes it complete
/// (152x2^-8 + 112x2^-9 + 24x2^-7 = 1).
pub const fixed_literal: LitDecoder = blk: {
    @setEvalBranchQuota(10_000);
    var decoder: LitDecoder = .{};
    decoder.build(&fixed_literal_lens) catch |err| @compileError(
        "fixed literal table: " ++ @errorName(err),
    );
    break :blk decoder;
};

/// `§3.2.6` — the fixed distance table, built at compile time.
pub const fixed_distance: DistDecoder = blk: {
    @setEvalBranchQuota(10_000);
    var decoder: DistDecoder = .{};
    decoder.build(&fixed_distance_lens) catch |err| @compileError(
        "fixed distance table: " ++ @errorName(err),
    );
    break :blk decoder;
};

/// The history a preset dictionary contributes: its last `history_len` bytes.
/// The window is 32 KiB, so a longer dictionary is cut to its tail for
/// matching (`§3.2.3`; zlib's `deflateSetDictionary` uses the tail the same
/// way) while its identifier still names the whole. `null` and an empty slice
/// are both no dictionary.
pub fn dictHistory(dict: ?[]const u8) []const u8 {
    const bytes = dict orelse return &.{};
    return bytes[bytes.len - @min(bytes.len, history_len) ..];
}

/// Decompress one raw deflate stream from `source` into `target` and return
/// the decoded length. `target` is a cap, not a size hint: the stream does not
/// record its decoded length, so size `target` from what you know about the
/// data, or stream with `Reader`. If the output does not fit, returns
/// `error.BufferTooSmall` before writing past `target`. A caller enforcing a
/// decoded-size limit sizes `target` from that limit, so the error means the
/// limit was exceeded and a retry with the same buffer cannot succeed. The
/// format's expansion ceiling is 1032:1 (`§3.2.5`: 258 bytes per
/// length/distance pair, two bits for the pair in a custom tree), so
/// `source.len` is no guide to the decoded size.
///
/// `dict` is the stream's preset dictionary or `null` (`§3.2.3`): the history
/// in front of the output, which a distance can reach into. Raw deflate names
/// no dictionary, so the caller vouches for the bytes; zlib's FDICT/DICTID is
/// the checked form (RFC 1950 §2.2). A dictionary longer than 32 KiB
/// contributes only its last 32 KiB.
///
/// Decoding stops at the first block with BFINAL set; bytes after it in
/// `source` are ignored (`§3.2.3`). A malformed or truncated stream returns the
/// matching `DecompressError`, and after any error `target` can hold a partial
/// prefix of the output that must not be used. Allocates nothing and uses a few
/// KiB of stack for the dynamic block's Huffman tables.
pub fn decompress(source: []const u8, target: []u8, dict: ?[]const u8) DecompressError!usize {
    var br: BitReader = .init(source);
    var out_pos: usize = 0;
    const history = dictHistory(dict);

    while (true) {
        const final = (try br.take(1)) != 0;
        // §3.2.3: BFINAL then BTYPE, two bits LSB-of-value first.
        const block_type: BlockType = @fromBackingInt(@intCast(try br.take(2)));
        switch (block_type) {
            .stored => try decodeStoredBlock(&br, target, &out_pos),
            .fixed => try decodeCompressedBlock(
                &br,
                target,
                &out_pos,
                &fixed_literal,
                &fixed_distance,
                history,
            ),
            .dynamic => {
                var literal: LitDecoder = .{};
                var distance: DistDecoder = .{};
                try readDynamicHeader(BitReader, &br, &literal, &distance);
                try decodeCompressedBlock(&br, target, &out_pos, &literal, &distance, history);
            },
            .reserved => return error.InvalidBlockType,
        }
        if (final) return out_pos;
    }
}

/// `§3.2.3` — BTYPE 00 stored, 01 fixed-Huffman, 10 dynamic-Huffman, 11
/// "reserved (error)". Shared with the streaming `Reader`, which dispatches on
/// the same header bits.
pub const BlockType = enum(u2) { stored = 0, fixed = 1, dynamic = 2, reserved = 3 };

/// `§3.2.4` — a stored block: byte-aligned, LEN and NLEN (u16 LE, NLEN the
/// one's complement of LEN), then LEN raw bytes.
///
/// A payload cut short copies the bytes that are present and then returns
/// `error.Truncated`, as the reference readers do (Go's `TestReaderTruncated`
/// pins the partial output). The prefix written is a prefix of the true output,
/// and the caller must not trust `target` after any error.
fn decodeStoredBlock(br: *BitReader, target: []u8, out_pos: *usize) DecompressError!void {
    try br.alignToByte();
    const header_pos: usize = @intCast(br.bit_pos / 8);
    if (br.source.len - header_pos < 4) return error.Truncated;
    const len = readInt(u16, br.source[header_pos..][0..2]);
    const nlen = readInt(u16, br.source[header_pos + 2 ..][0..2]);
    if (len != ~nlen) return error.WrongStoredBlockNlen;

    const data_pos = header_pos + 4;
    const present: usize = @min(len, br.source.len - data_pos);
    if (target.len - out_pos.* < present) return error.BufferTooSmall;
    fastmem.copy(u8, target[out_pos.*..][0..present], br.source[data_pos..][0..present]);
    out_pos.* += present;
    if (present < len) return error.Truncated;

    br.bit_pos = @as(u64, data_pos + len) * 8;
    br.rebase();
}

/// A Huffman block's payload: symbols from the merged literal/length alphabet
/// until the end-of-block symbol (`§3.2.7`), each length followed by a
/// distance and its match copy.
fn decodeCompressedBlock(
    br: *BitReader,
    target: []u8,
    out_pos: *usize,
    literal: *const LitDecoder,
    distance: *const DistDecoder,
    history: []const u8,
) DecompressError!void {
    // Neither slice grows. Once a batch runs short of input or room, the
    // single-symbol loop can finish the block with the usual error order.
    const byte_pos: usize = @intCast(br.bit_pos / 8);
    if (fast_decode.ready(br.source.len - byte_pos, target.len - out_pos.*)) {
        const result = try fast_decode.symbols(
            .target,
            br.source[byte_pos..],
            @truncate(br.bit_pos),
            target,
            out_pos.*,
            literal,
            distance,
            history,
        );
        out_pos.* = result.out_pos;
        br.bit_pos = @as(u64, byte_pos) * 8 + result.used_bits;
        br.rebase();
        if (result.end_of_block) return;
    }
    while (true) {
        const symbol = try literal.decode(BitReader, br);
        if (symbol < 256) {
            if (out_pos.* == target.len) return error.BufferTooSmall;
            target[out_pos.*] = @intCast(symbol);
            out_pos.* += 1;
            continue;
        }
        if (symbol == 256) return; // §3.2.7 — end of block
        // §3.2.6: values 286-287 "will never actually occur".
        if (symbol > 285) return error.InvalidCode;

        const length = try decodeLength(BitReader, br, symbol);
        const dist_symbol = try distance.decode(BitReader, br);
        // §3.2.6: distance codes 30-31 "will never actually occur".
        if (dist_symbol > 29) return error.InvalidCode;
        const match_distance = try decodeDistance(BitReader, br, dist_symbol);
        // §3.2.3: "a distance cannot refer past the beginning of the output
        // stream" — in the one-shot path the history is the dictionary
        // followed by `target`, which is the whole output.
        if (match_distance > out_pos.* + history.len) return error.InvalidMatch;
        if (target.len - out_pos.* < length) return error.BufferTooSmall;

        copyMatchHistory(target, out_pos.*, match_distance, length, history);
        out_pos.* += length;
    }
}

/// `§3.2.5` — read a match length: base + extra, computed without clamping. Code
/// 284 with extra bits 31 is 258, even though the table states 284's range as
/// 227-257, because zlib, Go, and std all decode it that way. `symbol` is a
/// length symbol (257-285); `Bits` is a bit source, as in
/// `HuffmanDecoder.decode`.
pub fn decodeLength(comptime Bits: type, br: *Bits, symbol: u16) Bits.ErrorSet!usize {
    const index: usize = symbol - 257;
    const extra = length_extra[index];
    const bits: usize = if (extra == 0) 0 else @intCast(try br.take(extra));
    return length_base[index] + bits;
}

/// `§3.2.5` — read a match distance: base + extra for a distance symbol
/// (0-29), which is 1-32768.
pub fn decodeDistance(comptime Bits: type, br: *Bits, symbol: u16) Bits.ErrorSet!usize {
    const index: usize = symbol;
    const extra = distance_extra[index];
    const bits: usize = if (extra == 0) 0 else @intCast(try br.take(extra));
    return distance_base[index] + bits;
}

/// `§3.2.7` — read a dynamic block's header from `br` and build its literal/length
/// and distance tables: HLIT, HDIST, HCLEN, the precode lengths in their
/// scrambled order, then the HLIT + HDIST code lengths as one sequence that a
/// repeat code can carry across the literal/distance boundary. Returns
/// `error.Truncated` if the input ends; `error.InvalidDynamicBlockHeader` for
/// HLIT above 286, HDIST above 30, an empty precode set, or a repeat with
/// nothing to repeat or running past the lengths; and the `TreeError`s for an
/// invalid code-length set.
pub fn readDynamicHeader(
    comptime Bits: type,
    br: *Bits,
    literal: *LitDecoder,
    distance: *DistDecoder,
) Bits.ErrorSet!void {
    const hlit: usize = @as(usize, @intCast(try br.take(5))) + 257;
    const hdist: usize = @as(usize, @intCast(try br.take(5))) + 1;
    const hclen: usize = @as(usize, @intCast(try br.take(4))) + 4;
    // §3.2.7's parentheticals read wider, but no base/extra values exist past
    // 285/29, and zlib, Go, and std cap both alphabets.
    if (hlit > 286 or hdist > 30) return error.InvalidDynamicBlockHeader;

    var precode_lens: [19]u4 = @splat(0);
    for (codegen_order[0..hclen]) |symbol| {
        precode_lens[symbol] = @intCast(try br.take(3));
    }
    var precode: PrecodeDecoder = .{};
    try precode.build(&precode_lens);

    var lens: [286 + 30]u4 = @splat(0);
    const total = hlit + hdist;
    var pos: usize = 0;
    while (pos < total) {
        const symbol = try precode.decode(Bits, br);
        if (symbol < 16) {
            lens[pos] = @intCast(symbol);
            pos += 1;
            continue;
        }
        if (symbol == 16) {
            // Repeat the previous code length 3-6 times (§3.2.7).
            if (pos == 0) return error.InvalidDynamicBlockHeader;
            const repeat: usize = @as(usize, @intCast(try br.take(2))) + 3;
            if (pos + repeat > total) return error.InvalidDynamicBlockHeader;
            fastmem.set(u4, lens[pos..][0..repeat], lens[pos - 1]);
            pos += repeat;
            continue;
        }
        if (symbol == 17 or symbol == 18) {
            // Repeat a zero code length 3-10 (17) or 11-138 (18) times.
            const repeat: usize = if (symbol == 17)
                @as(usize, @intCast(try br.take(3))) + 3
            else
                @as(usize, @intCast(try br.take(7))) + 11;
            if (pos + repeat > total) return error.InvalidDynamicBlockHeader;
            fastmem.set(u4, lens[pos..][0..repeat], 0);
            pos += repeat;
            continue;
        }
        return error.InvalidDynamicBlockHeader; // precode symbols are 0-18
    }

    try literal.build(lens[0..hlit]);
    try distance.build(lens[hlit..][0..hdist]);
}

/// Copy `length` bytes from `match_distance` back in `target` (`§3.2.3`).
/// `match_distance <= out_pos` and `out_pos + length <= target.len` are the
/// caller's guarantees. A match can overlap the bytes it is writing — the
/// referenced string repeats — so the overlapping case replicates the
/// `match_distance`-byte pattern.
pub fn copyMatch(target: []u8, out_pos: usize, match_distance: usize, length: usize) void {
    assert(match_distance > 0);
    assert(match_distance <= out_pos);
    assert(out_pos + length <= target.len);
    copyMatchInner(target, out_pos, match_distance, length);
}

/// Copy `length` bytes from `match_distance` back in `target` (`§3.2.3`),
/// where the history before `target` is `history` (the preset dictionary's
/// last `history_len` bytes; empty when the stream has none). A match deeper
/// than the output starts in `history` and continues at the output's start:
/// the dictionary is conceptually in front of the output, so the byte after
/// its last is `target[0]` (`§3.2.3`). `match_distance <= out_pos +
/// history.len` and `out_pos + length <= target.len` are the caller's
/// guarantees.
pub fn copyMatchHistory(
    target: []u8,
    out_pos: usize,
    match_distance: usize,
    length: usize,
    history: []const u8,
) void {
    if (match_distance <= out_pos) {
        copyMatchInner(target, out_pos, match_distance, length);
        return;
    }
    // The match's first bytes are the dictionary's last
    // `match_distance - out_pos`, and its tail continues at the output's
    // start, where the distance is the position reached.
    const from_history = @min(length, match_distance - out_pos);
    const start = history.len - (match_distance - out_pos);
    fastmem.copy(u8, target[out_pos..][0..from_history], history[start..][0..from_history]);
    if (from_history == length) return;
    copyMatchInner(target, out_pos + from_history, out_pos + from_history, length - from_history);
}

/// The copy both entry points share: `match_distance <= out_pos`.
fn copyMatchInner(target: []u8, out_pos: usize, match_distance: usize, length: usize) void {
    if (match_distance >= length) {
        const source = target[out_pos - match_distance ..][0..length];
        fastmem.copy(u8, target[out_pos..][0..length], source);
        return;
    }
    if (match_distance == 1) {
        // Single-byte run: §3.2.3's <length = 5, distance = 2> at distance 1.
        fastmem.set(u8, target[out_pos..][0..length], target[out_pos - 1]);
        return;
    }
    // Overlapping. Write one period, then double the written region until
    // `length` bytes are out: every copy's destination starts at or past its
    // source's end, so each one is a plain `fastmem.copy`.
    const first = @min(match_distance, length);
    fastmem.copy(u8, target[out_pos..][0..first], target[out_pos - match_distance ..][0..first]);
    var written = first;
    while (written < length) {
        const n = @min(written, length - written);
        fastmem.copy(u8, target[out_pos + written ..][0..n], target[out_pos..][0..n]);
        written += n;
    }
}

test "bit reader: LSB-first fill" {
    // Spec: rfc1951-deflate.txt §3.1.1 — "Data elements are packed into bytes
    // in order of increasing bit number within the byte, i.e., starting with
    // the least-significant bit of the byte", and a 9th bit spills into bit 0
    // of the next byte.
    var br: BitReader = .init(&[_]u8{ 0b1010_0101, 0b1100_0011 });
    try testing.expectEqual(@as(u64, 1), try br.take(1));
    try testing.expectEqual(@as(u64, 0), try br.take(1));
    try testing.expectEqual(@as(u64, 1), try br.take(1));
    try testing.expectEqual(@as(u64, 0b10100), try br.take(5));
    // Bit 8 is the first bit of the second byte.
    try testing.expectEqual(@as(u64, 0b1), try br.take(1));
    try testing.expectEqual(@as(u64, 0b1), try br.take(1));
    try testing.expectEqual(@as(u64, 0b110000), try br.take(6));
    try testing.expectError(error.Truncated, br.take(1));
}

test "bit reader: §3.1 multi-byte numbers are least-significant byte first" {
    // Spec: rfc1951-deflate.txt §3.1 — "the decimal number 520 is stored as
    // 00001000 00000010", i.e. 0x08 0x02 little-endian.
    var br: BitReader = .init(&[_]u8{ 0x08, 0x02 });
    try testing.expectEqual(@as(u64, 520), try br.take(16));
}

test "bit reader: peek past the end reads zeros, take fails" {
    // Spec: rfc1951-deflate.txt §3.1.1 — a peek is not a read; only `take`
    // consumes, and a truncated stream must return an error.
    var br: BitReader = .init(&[_]u8{0xFF});
    try testing.expectEqual(@as(u64, 0xFF), try br.peek(8));
    try testing.expectEqual(@as(u64, 0xFF), try br.peek(15)); // high bits read as zero
    try testing.expectError(error.Truncated, br.take(9));
    try testing.expectEqual(@as(u64, 0xFF), try br.take(8));
    try testing.expectError(error.Truncated, br.take(1));
}

test "bit reader: alignToByte skips to the boundary, padding need not be zero" {
    // Spec: rfc1951-deflate.txt §3.2.4 — "any bits of input up to the next
    // byte boundary are ignored". The skipped bits here are 1s, which a
    // decoder must not require to be zero.
    var br: BitReader = .init(&[_]u8{ 0b1111_1010, 0x11 });
    try testing.expectEqual(@as(u64, 0b010), try br.take(3));
    try br.alignToByte();
    try testing.expectEqual(@as(usize, 8), br.bit_pos);
    try testing.expectEqual(@as(u64, 0x11), try br.take(8));
}

test "decompress: stored block" {
    // Spec: rfc1951-deflate.txt §3.2.4 — BFINAL=1, BTYPE=00, then LEN/NLEN
    // (u16 LE, NLEN the one's complement) and LEN raw bytes.
    const source = [_]u8{ 0x01, 0x03, 0x00, 0xFC, 0xFF, 'a', 'b', 'c' };
    var target: [8]u8 = undefined;
    const n = try decompress(&source, &target, null);
    try testing.expectEqual(@as(usize, 3), n);
    try testing.expectEqualSlices(u8, "abc", target[0..n]);
}

test "decompress: stored block LEN 0 is legal" {
    // Spec: rfc1951-deflate.txt §3.2.4 — LEN is 0-65535, so an empty block is
    // legal; §3.2.3's BFINAL still ends the stream.
    const source = [_]u8{ 0x01, 0x00, 0x00, 0xFF, 0xFF };
    var target: [1]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), try decompress(&source, &target, null));
}

test "decompress: wrong stored NLEN" {
    // Spec: rfc1951-deflate.txt §3.2.4 — "NLEN is the one's complement of
    // LEN". 0xFC is ~3, 0xFD is not.
    const source = [_]u8{ 0x01, 0x03, 0x00, 0xFD, 0xFF, 'a', 'b', 'c' };
    var target: [8]u8 = undefined;
    try testing.expectError(error.WrongStoredBlockNlen, decompress(&source, &target, null));
}

test "decompress: reserved block type" {
    // Spec: rfc1951-deflate.txt §3.2.3 — BTYPE 11 is "reserved (error)".
    const source = [_]u8{0b0000_0111};
    var target: [1]u8 = undefined;
    try testing.expectError(error.InvalidBlockType, decompress(&source, &target, null));
}

test "decompress: empty input is truncated" {
    // Spec: rfc1951-deflate.txt §3.2.3 — a stream is a sequence of blocks and
    // the last one has BFINAL=1; no input means no final block.
    var target: [1]u8 = undefined;
    try testing.expectError(error.Truncated, decompress("", &target, null));
}

test "decompress: target too small for a stored block" {
    // `target` is a cap: a stream that does not fit is `error.BufferTooSmall`,
    // reported before the overflowing write.
    const source = [_]u8{ 0x01, 0x03, 0x00, 0xFC, 0xFF, 'a', 'b', 'c' };
    var target: [2]u8 = undefined;
    try testing.expectError(error.BufferTooSmall, decompress(&source, &target, null));
}

test "decompress: truncated stored payload writes its available prefix" {
    // Spec: rfc1951-deflate.txt §3.2.4 — LEN 12 but only 5 payload bytes are
    // present. The reference readers emit the 5 bytes and then fail; the
    // caller must not trust `target` past the error.
    const source = [_]u8{ 0x00, 0x0C, 0x00, 0xF3, 0xFF, 'h', 'e', 'l', 'l', 'o' };
    var target: [16]u8 = undefined;
    fastmem.set(u8, &target, 0xAA);
    try testing.expectError(error.Truncated, decompress(&source, &target, null));
    try testing.expectEqualSlices(u8, "hello", target[0..5]);
    try testing.expectEqual(@as(u8, 0xAA), target[5]);
}

test "copyMatch: non-overlapping" {
    var buf: [64]u8 = undefined;
    fastmem.set(u8, &buf, 0);
    fastmem.copy(u8, buf[0..8], "abcdefgh");
    copyMatch(&buf, 16, 16, 8);
    try testing.expectEqualSlices(u8, "abcdefgh", buf[16..24]);
}

test "copyMatch: §3.2.3's overlap example (length 5, distance 2)" {
    // Spec: rfc1951-deflate.txt §3.2.3 — "if the last 2 bytes decoded have
    // values X and Y, a string reference with <length = 5, distance = 2> adds
    // X,Y,X,Y,X to the output stream".
    var buf: [7]u8 = undefined;
    buf[0] = 'X';
    buf[1] = 'Y';
    copyMatch(&buf, 2, 2, 5);
    try testing.expectEqualSlices(u8, "XYXYXYX", &buf);
}

test "copyMatch: every distance and length combination" {
    // The overlapping pattern replication, swept over the small space: a
    // period of `distance` bytes, then `length` bytes of it.
    var buf: [256]u8 = undefined;
    var want: [256]u8 = undefined;
    for (1..33) |match_distance| {
        for (1..65) |length| {
            for (&buf, 0..) |*b, i| b.* = @intCast(i);
            fastmem.copy(u8, &want, &buf);
            for (0..length) |i| want[match_distance + i] = want[i];
            copyMatch(&buf, match_distance, match_distance, length);
            const end = match_distance + length;
            try testing.expectEqualSlices(u8, want[0..end], buf[0..end]);
        }
    }
}

test "copyMatchHistory: a match deeper than the output starts in the dictionary" {
    // `§3.2.3` — "a distance can refer to that part of the output stream
    // anyway": with a preset dictionary the history starts at the
    // dictionary's first byte, and the byte after its last is the output's
    // first. The window here is ["abcd"] ["x"], and a match at distance 5
    // from output position 1 reads the dictionary's four bytes and then the
    // output's own start.
    var buf: [16]u8 = undefined;
    fastmem.set(u8, &buf, 0xAA);
    buf[0] = 'x';
    copyMatchHistory(&buf, 1, 5, 6, "abcd");
    try testing.expectEqualSlices(u8, "xabcdxa", buf[0..7]);
    try testing.expectEqual(@as(u8, 0xAA), buf[7]);

    // A match that ends inside the dictionary copies only its part: distance
    // 5 from position 1 covers the whole dictionary and one output byte.
    var short: [8]u8 = undefined;
    fastmem.set(u8, &short, 0xAA);
    short[0] = 'x';
    copyMatchHistory(&short, 1, 5, 2, "abcd");
    try testing.expectEqualSlices(u8, "xab", short[0..3]);
    try testing.expectEqual(@as(u8, 0xAA), short[3]);

    // A match wholly inside the output is the plain copy: the history is not
    // consulted (the sweep above pins the overlap rule).
    var in_output: [8]u8 = undefined;
    fastmem.set(u8, &in_output, 0xAA);
    fastmem.copy(u8, in_output[0..2], "xy");
    copyMatchHistory(&in_output, 2, 2, 4, "abcd");
    try testing.expectEqualSlices(u8, "xyxyxy", in_output[0..6]);
}

test "dictHistory: the dictionary's last 32 KiB" {
    // `§3.2.3`'s window is 32 KiB, so a longer dictionary contributes only its
    // tail — while its identifier still names the whole (zlib's DICTID;
    // RFC 1950 §2.2). `null` and an empty slice are both no dictionary.
    try testing.expectEqual(@as(usize, 0), dictHistory(null).len);
    try testing.expectEqual(@as(usize, 0), dictHistory("").len);
    try testing.expectEqual(@as(usize, 4), dictHistory("abcd").len);

    var big: [history_len + 64]u8 = undefined;
    for (&big, 0..) |*b, i| b.* = @truncate(i);
    const tail = dictHistory(&big);
    try testing.expectEqual(@as(usize, history_len), tail.len);
    try testing.expectEqualSlices(u8, big[big.len - history_len ..], tail);
}

test "build: oversubscribed and incomplete sets" {
    // Spec: rfc1951-deflate.txt §3.2.2, §3.2.7 — oversubscribed sets are always
    // rejected; incomplete sets are rejected unless the longest code is 1 bit.
    var d: DistDecoder = .{};
    // Kraft sum 1/2 + 1/4 + 1/8 + 1/8 = 1 is complete.
    try d.build(&.{ 1, 2, 3, 3 });
    // 1/2 + 1/4 + 1/4 + 1/4 = 5/4 > 1.
    try testing.expectError(error.OversubscribedHuffmanTree, d.build(&.{ 1, 2, 2, 2 }));
    // 1/2 + 1/4 + 1/8 = 7/8 < 1, longest code 3 bits.
    try testing.expectError(error.IncompleteHuffmanTree, d.build(&.{ 1, 2, 3, 0 }));
    // A single 1-bit code is the one legal incomplete shape (§3.2.7).
    try d.build(&.{ 1, 0, 0, 0 });
}

test "build: literal/length trees need a code for 256" {
    // Spec: rfc1951-deflate.txt §3.2.7 — a literal/length tree with no code for
    // 256 is rejected up front, at table build, because no block could end; an
    // empty precode tree is the same situation one level up.
    var lens: [288]u4 = @splat(0);
    lens[0] = 1;
    lens[1] = 1; // complete, but no code for 256
    var lit: LitDecoder = .{};
    try testing.expectError(error.MissingEndOfBlockCode, lit.build(&lens));

    const empty: [19]u4 = @splat(0);
    var pre: PrecodeDecoder = .{};
    try testing.expectError(error.InvalidDynamicBlockHeader, pre.build(&empty));
    var d: DistDecoder = .{};
    try d.build(empty[0..4]); // zero distance codes are legal
}
