//! Canonical Huffman decode tables for bzip2 (`C:huffman.c:170-200`,
//! `C:decompress.c:74-102`; T §2.2.3.2.3).
//!
//! The table construction is the reference's `BZ2_hbCreateDecodeTables`: `perm`
//! lists symbols by ascending code length then symbol value, `base` and
//! `limit` bracket the valid integer range at each length, and decode walks
//! `limit` one bit at a time. The reference does not check a Kraft sum: an
//! incomplete or over-subscribed tree still decodes every bit pattern that
//! lands inside its tables (T §2.2.3.2.3, Appendix B), and only errors when a
//! pattern runs past the longest code length. The decode below keeps that
//! behavior and adds the safe `perm` bound (`alpha_size`): with the reference
//! tables a landed index is always inside the declared alphabet, so the bound
//! rejects nothing libbzip2 accepts.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const bits_mod = @import("bits.zig");
const common = @import("common.zig");

/// The symbol decode's own refusal. Composed with `Bits.ErrorSet` where it
/// is called.
pub const Error = error{
    /// `C:decompress.c:91-100` — a code exceeds 20 bits, or its landed index
    /// is outside the declared alphabet.
    BadHuffmanCode,
};

/// The minimum and maximum non-zero code lengths in `lengths`. Every symbol
/// carries a length in `1..20`, so both are meaningful for `alpha_size >= 1`.
pub const LengthRange = struct { min: u8, max: u8 };

/// `C:decompress.c:337-347` — scan the lengths for the minimum and maximum.
pub fn lengthRange(lengths: []const u8) LengthRange {
    assert(lengths.len > 0);
    var min: u8 = 32;
    var max: u8 = 0;
    for (lengths) |length| {
        assert(length >= 1);
        assert(length <= common.max_huffman_len);
        if (length < min) min = length;
        if (length > max) max = length;
    }
    assert(min <= max);
    return .{ .min = min, .max = max };
}

/// `C:huffman.c:170-200` — `BZ2_hbCreateDecodeTables`, limited to the
/// reference's `BZ_MAX_CODE_LEN` (23) initialized entries.
///
/// `limit` and `base` must hold at least `common.max_code_len` entries;
/// `perm` must hold `alpha_size`; `lengths` is `alpha_size` long with every
/// length in `min_len..max_len`.
pub fn createDecodeTables(
    limit: []i32,
    base: []i32,
    perm: []u16,
    lengths: []const u8,
    min_len: u8,
    max_len: u8,
    alpha_size: usize,
) void {
    assert(limit.len >= common.max_code_len);
    assert(base.len >= common.max_code_len);
    assert(perm.len >= alpha_size);
    assert(lengths.len >= alpha_size);
    assert(min_len >= 1);
    assert(min_len <= max_len);
    assert(max_len <= common.max_huffman_len);

    // perm[0..alpha_size]: symbols ordered by ascending code length, then
    // ascending symbol value.
    var pp: usize = 0;
    var length: u8 = min_len;
    while (length <= max_len) : (length += 1) {
        for (lengths[0..alpha_size], 0..) |entry, symbol| {
            if (entry == length) {
                perm[pp] = @intCast(symbol);
                pp += 1;
            }
        }
    }
    assert(pp == alpha_size);

    for (base[0..common.max_code_len]) |*entry| entry.* = 0;
    for (lengths[0..alpha_size]) |entry| base[entry + 1] += 1;
    for (1..common.max_code_len) |i| base[i] += base[i - 1];

    for (limit[0..common.max_code_len]) |*entry| entry.* = 0;
    var vec: i32 = 0;
    length = min_len;
    while (length <= max_len) : (length += 1) {
        vec += base[length + 1] - base[length];
        limit[length] = vec - 1;
        vec <<= 1;
    }
    length = min_len + 1;
    while (length <= max_len) : (length += 1) {
        base[length] = ((limit[length - 1] + 1) << 1) - base[length];
    }
}

/// `C:decompress.c:74-102` — the `GET_MTF_VAL` bit loop over one tree's
/// tables: `zn` starts at the tree's minimum length, and each failed
/// `zvec <= limit[zn]` test reads one more bit until a length accepts or the
/// 20-bit cap is passed. Returns the symbol value in `0..alpha_size`.
pub fn decodeSymbol(
    comptime Bits: type,
    bits: *Bits,
    limit: *const [common.max_alpha_size]i32,
    base: *const [common.max_alpha_size]i32,
    perm: *const [common.max_alpha_size]u16,
    min_len: u8,
    alpha_size: usize,
) (Bits.ErrorSet || Error)!u16 {
    assert(min_len >= 1);
    assert(min_len <= common.max_huffman_len);
    assert(alpha_size >= 1);
    assert(alpha_size <= common.max_alpha_size);

    var zn: u8 = min_len;
    var zvec: i32 = @intCast(try bits.take(@intCast(zn)));
    while (true) {
        if (zn > common.max_huffman_len) return error.BadHuffmanCode;
        if (zvec <= limit[zn]) break;
        zn += 1;
        const bit: i32 = @intCast(try bits.take(1));
        zvec = zvec * 2 + bit;
    }
    const index = zvec - base[zn];
    if (index < 0) return error.BadHuffmanCode;
    const slot: usize = @intCast(index);
    // C:decompress.c:96-99 checks `zvec - base >= BZ_MAX_ALPHA_SIZE` (258);
    // `alpha_size` is the exact bound of the initialized perm prefix. With
    // the reference tables `slot < alpha_size` always holds for a landed
    // `zvec`, so this is a safe-refusal guard, never a divergence.
    if (slot >= alpha_size) return error.BadHuffmanCode;
    assert(slot < common.max_alpha_size);
    return perm[slot];
}

// ---------------------------------------------------------------------------
// Tests. Spec: C:huffman.c:170-200 (table construction), C:decompress.c:74-102
// (the decode loop), T §2.2.3.2.3 and Appendix B (degenerate trees).
// ---------------------------------------------------------------------------

/// Build one table and wrap a slice reader over `source`.
const TestTree = struct {
    limit: [common.max_alpha_size]i32 = undefined,
    base: [common.max_alpha_size]i32 = undefined,
    perm: [common.max_alpha_size]u16 = undefined,
    min_len: u8,

    fn init(self: *TestTree, lengths: []const u8) void {
        const range = lengthRange(lengths);
        createDecodeTables(
            &self.limit,
            &self.base,
            &self.perm,
            lengths,
            range.min,
            range.max,
            lengths.len,
        );
        self.min_len = range.min;
    }

    fn decode(self: *const TestTree, source: []const u8, alpha_size: usize) !u16 {
        var br: bits_mod.BitReader = .init(source);
        return decodeSymbol(
            bits_mod.BitReader,
            &br,
            &self.limit,
            &self.base,
            &self.perm,
            self.min_len,
            alpha_size,
        );
    }
};

test "huffman: a complete canonical tree decodes by code length and symbol" {
    // T §2.2.3.2.3 — lengths [1, 2, 2] are a complete prefix code: symbol 0
    // is code 0, symbol 1 is 10, symbol 2 is 11.
    var tree: TestTree = undefined;
    tree.init(&[_]u8{ 1, 2, 2 });
    try testing.expectEqual(@as(u16, 0), try tree.decode(&[_]u8{0b0_000_0000}, 3));
    try testing.expectEqual(@as(u16, 1), try tree.decode(&[_]u8{0b10_000000}, 3));
    try testing.expectEqual(@as(u16, 2), try tree.decode(&[_]u8{0b11_000000}, 3));
}

test "huffman: an under-subscribed tree decodes its codes and rejects the gap" {
    // T §2.2.3.2.3 Appendix B — lengths [1, 3, 3] leave the code space
    // incomplete (1/2 + 1/8 + 1/8); the reference accepts the valid patterns
    // 0, 100, 101 and walks the unassigned prefix 11 to the 20-bit cap,
    // which is C:decompress.c:92-93's BZ_DATA_ERROR.
    var tree: TestTree = undefined;
    tree.init(&[_]u8{ 1, 3, 3 });
    try testing.expectEqual(@as(u16, 0), try tree.decode(&[_]u8{0b0000_0000}, 3));
    try testing.expectEqual(@as(u16, 1), try tree.decode(&[_]u8{0b1000_0000}, 3));
    try testing.expectEqual(@as(u16, 2), try tree.decode(&[_]u8{0b1010_0000}, 3));
    // A prefix of ones never lands on a limit; the loop must stop at 20.
    // Twenty-one bits are needed: the cap test runs after the 21st bit's
    // read, so fewer bits than that starve in the bit reader instead.
    try testing.expectError(error.BadHuffmanCode, tree.decode(&[_]u8{ 0xFF, 0xFF, 0xFF }, 3));
    try testing.expectError(
        error.BadHuffmanCode,
        tree.decode(&[_]u8{ 0b1100_0000, 0xFF, 0xFF }, 3),
    );
}

test "huffman: an over-subscribed tree decodes the reference's reachable codes" {
    // T §2.2.3.2.3 (dsnet PrefixTrees1) — lengths [1, 1, 1, 2] exceed the
    // code space; the reference's tables accept the two length-1 codes and
    // never reach symbols 2 or 3. The decoder must match, not reject.
    var tree: TestTree = undefined;
    tree.init(&[_]u8{ 1, 1, 1, 2 });
    try testing.expectEqual(@as(u16, 0), try tree.decode(&[_]u8{0b0000_0000}, 4));
    try testing.expectEqual(@as(u16, 1), try tree.decode(&[_]u8{0b1000_0000}, 4));
    // Both bit patterns of length 1 land on limit[1] = 2; the length-2
    // symbol is unreachable in the reference's tables.
    try testing.expectEqual(@as(u16, 1), try tree.decode(&[_]u8{0b1100_0000}, 4));
}

test "huffman: a starved gap is Truncated; past 20 bits it is BadHuffmanCode" {
    // C:decompress.c:90-93 — at zn = 20 the failed limit test increments to
    // 21 and reads one more bit before the cap check. A stream that ends
    // before that bit is Truncated; 21 bits of the unassigned prefix reach
    // BadHuffmanCode.
    var tree: TestTree = undefined;
    tree.init(&[_]u8{ 1, 3, 3 });
    try testing.expectError(error.Truncated, tree.decode(&[_]u8{ 0xFF, 0xFF }, 3));
    try testing.expectError(error.BadHuffmanCode, tree.decode(&[_]u8{ 0xFF, 0xFF, 0xFF }, 3));
}
