//! The bzip2 framing and tree-description layers (`C:decompress.c:197-353`,
//! `C:huffman.c:170-200`; T §2.2.2-§2.2.3.2).
//!
//! The bit source is spelled out by the caller: a type with `take(n)` and an
//! `ErrorSet`, such as `bits.BitReader` over a slice or the streaming
//! reader's bit source over its input. Every function composes the source's
//! error set (`Truncated`, and the streaming reader's `ReadFailed`) with the
//! format's own names.
//!
//! What lives here: the stream header (`BZh` + level), the 48-bit block/end
//! magic dispatch, the block header fields (BlockCRC, randomized bit,
//! origPtr), the symbol map, the selector tables with their unary MTF
//! encoding, the delta-coded code lengths, and the construction of the
//! `limit`/`base`/`perm` decode tables. The MTF/RLE2 symbol stream, inverse
//! BWT, RLE1 expansion, and checksum fold are `block.zig` and `bwt.zig`.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const bits_mod = @import("bits.zig");
const Buffer = @import("buffer.zig").Buffer;
const common = @import("common.zig");
const huffman = @import("huffman.zig");

/// The framing and tree-description error names. `Truncated` arrives from
/// the bit source; `Bits.ErrorSet` is composed in `Errors`.
pub const Error = error{
    /// `C:decompress.c:197-209` — `BZh[1-9]` was violated.
    BadHeader,
    /// `C:decompress.c:222-235,588-599` — a 48-bit block or end marker is
    /// not one of the two valid patterns (`BadBlockMagic`, T7).
    BadBlockMagic,
    /// `C:decompress.c:283-284` — the symbol map is empty.
    BadSymbolMap,
    /// `C:decompress.c:287-288` — nGroups is outside 2..6.
    BadTreeCount,
    /// `C:decompress.c:289-290` — nSelectors is zero.
    BadSelectorCount,
    /// `C:decompress.c:291-306,76-79` — a selector's unary value reaches
    /// nGroups, or the selector list runs out before the end-of-block.
    BadSelector,
    /// `C:decompress.c:322-335` — a code length leaves 1..20.
    BadCodeLength,
    /// `C:decompress.c:253-264` — the early 24-bit origPtr bound.
    BadOrigPtr,
};

/// The composed error set for a bit source of `Bits`'s kind.
pub fn Errors(comptime Bits: type) type {
    return Bits.ErrorSet || Error;
}

/// `C:decompress.c:197-209`; T §2.2.2 — the stream header's level digit.
pub const StreamHeader = struct {
    /// `blockSize100k`, 1..9.
    level: u8,
};

/// `C:decompress.c:197-209` — read `'B' 'Z' 'h'` and the level digit
/// `'1'..'9'`. A wrong byte is `BadHeader` as soon as it is read; an input
/// that ends inside the header is `Truncated`.
pub fn readStreamHeader(comptime Bits: type, bits: *Bits) Errors(Bits)!StreamHeader {
    if (try bits.take(8) != 'B') return error.BadHeader;
    if (try bits.take(8) != 'Z') return error.BadHeader;
    if (try bits.take(8) != 'h') return error.BadHeader;
    const digit = try bits.take(8);
    if (digit < common.level_first) return error.BadHeader;
    if (digit > common.level_last) return error.BadHeader;
    return .{ .level = @intCast(digit - common.level_first + 1) };
}

/// The two markers that follow the header (`C:decompress.c:222-225`;
/// T §2.2.3, §2.2.4).
pub const Magic = enum { block, end };

/// `C:decompress.c:222-235,588-599` — read the 48-bit marker one byte at a
/// time, exactly as the reference does: a wrong byte is `BadBlockMagic` at
/// that byte (even if the input ends after it), and only a valid prefix that
/// runs out is `Truncated`.
pub fn readMagic(comptime Bits: type, bits: *Bits) Errors(Bits)!Magic {
    const first = try bits.take(8);
    if (first == 0x17) {
        if (try bits.take(8) != 0x72) return error.BadBlockMagic;
        if (try bits.take(8) != 0x45) return error.BadBlockMagic;
        if (try bits.take(8) != 0x38) return error.BadBlockMagic;
        if (try bits.take(8) != 0x50) return error.BadBlockMagic;
        if (try bits.take(8) != 0x90) return error.BadBlockMagic;
        return .end;
    }
    if (first != 0x31) return error.BadBlockMagic;
    if (try bits.take(8) != 0x41) return error.BadBlockMagic;
    if (try bits.take(8) != 0x59) return error.BadBlockMagic;
    if (try bits.take(8) != 0x26) return error.BadBlockMagic;
    if (try bits.take(8) != 0x53) return error.BadBlockMagic;
    if (try bits.take(8) != 0x59) return error.BadBlockMagic;
    return .block;
}

/// `C:decompress.c:241-264`; T §2.2.3.1 — the block header: BlockCRC,
/// Randomized, OrigPtr.
pub const BlockHeader = struct {
    /// CRC-32/BZIP2 of the block's decoded bytes.
    block_crc: u32,
    /// The randomization bit; 1 means the `rNums` mask applies before RLE1.
    randomized: bool,
    /// 24-bit origin pointer into the sorted BWT matrix.
    orig_ptr: u32,
};

/// `C:decompress.c:241-264` — read the block's 32-bit CRC, 1-bit
/// randomization flag, and 24-bit `origPtr`, and apply the reference's early
/// bound `origPtr <= 10 + 100000*level` (`C:decompress.c:263-264`). The real
/// bound `origPtr < nblock` is checked after the end-of-block symbol.
pub fn readBlockHeader(comptime Bits: type, bits: *Bits, level: u8) Errors(Bits)!BlockHeader {
    assert(level >= 1);
    assert(level <= 9);
    const block_crc: u32 = try bits.take(32);
    const randomized = (try bits.take(1)) != 0;
    const orig_ptr: u32 = try bits.take(24);
    if (orig_ptr > common.earlyOrigPtrLimit(level)) return error.BadOrigPtr;
    return .{
        .block_crc = block_crc,
        .randomized = randomized,
        .orig_ptr = orig_ptr,
    };
}

/// `C:decompress.c:601-609` — the stream footer's 32-bit stored combined CRC,
/// big-endian in bit order.
pub fn readCombinedCrc(comptime Bits: type, bits: *Bits) Errors(Bits)!u32 {
    return bits.take(32);
}

/// `C:decompress.c:266-284`; T §2.2.3.2.1 — read the two-level symbol map:
/// the 16 group bits, then one 16-bit sub-map per set group. Writes the used
/// byte values in ascending order into `buffer.mtf[0..n_in_use]` and returns
/// `nInUse`; an empty map is `BadSymbolMap`.
pub fn readSymbolMap(comptime Bits: type, bits: *Bits, buffer: *Buffer) Errors(Bits)!usize {
    buffer.in_use = .{ 0, 0, 0, 0 };
    const groups: u32 = try bits.take(16);
    var group: usize = 0;
    while (group < 16) : (group += 1) {
        const group_bit = @as(u32, 1) << @intCast(15 - group);
        if ((groups & group_bit) == 0) continue;
        const sub: u32 = try bits.take(16);
        var index: usize = 0;
        while (index < 16) : (index += 1) {
            const bit = @as(u32, 1) << @intCast(15 - index);
            if ((sub & bit) == 0) continue;
            const byte = group * 16 + index;
            buffer.in_use[byte / 64] |= @as(u64, 1) << @intCast(byte % 64);
        }
    }
    var n_in_use: usize = 0;
    for (0..256) |byte| {
        const word = buffer.in_use[byte / 64];
        if (((word >> @intCast(byte % 64)) & 1) == 0) continue;
        buffer.mtf[n_in_use] = @intCast(byte);
        n_in_use += 1;
    }
    if (n_in_use == 0) return error.BadSymbolMap;
    return n_in_use;
}

/// What `readSelectors` parsed.
pub const SelectorCounts = struct {
    /// The 3-bit nGroups, 2..6.
    n_groups: u8,
    /// nSelectors after the reference's clamp to `max_selectors` (the wire
    /// count may be larger; every wire selector was read and validated).
    n_selectors: u16,
};

/// `C:decompress.c:287-320`; T §2.2.3.2.2 — read nGroups (3 bits, 2..6),
/// nSelectors (15 bits, at least 1), the unary selector list (`j` one bits
/// then a zero, `j < nGroups`), and inverse-MTF it over `0..nGroups-1`.
/// Every wire selector is read and validated; only the first
/// `max_selectors` are stored and the count is clamped to that, as libbzip2
/// does (`C:decompress.c:291-306`, T10).
pub fn readSelectors(
    comptime Bits: type,
    bits: *Bits,
    buffer: *Buffer,
) Errors(Bits)!SelectorCounts {
    const groups_raw: u32 = try bits.take(3);
    if (groups_raw < 2) return error.BadTreeCount;
    if (groups_raw > common.n_groups) return error.BadTreeCount;
    const group_count: u8 = @intCast(groups_raw);
    const wire_count: usize = try bits.take(15);
    if (wire_count < 1) return error.BadSelectorCount;

    var i: usize = 0;
    while (i < wire_count) : (i += 1) {
        var j: u32 = 0;
        while (true) {
            if (try bits.take(1) == 0) break;
            j += 1;
            if (j >= group_count) return error.BadSelector;
        }
        if (i < common.max_selectors) buffer.selectors[i] = @intCast(j);
    }
    const kept: usize = @min(wire_count, common.max_selectors);

    var pos: [common.n_groups]u8 = undefined;
    for (0..group_count) |v| pos[v] = @intCast(v);
    for (buffer.selectors[0..kept]) |*selector| {
        const v: usize = selector.*;
        assert(v < group_count);
        const tmp = pos[v];
        var k = v;
        while (k > 0) : (k -= 1) pos[k] = pos[k - 1];
        pos[0] = tmp;
        selector.* = tmp;
    }
    return .{ .n_groups = group_count, .n_selectors = @intCast(kept) };
}

/// `C:decompress.c:322-353`; T §2.2.3.2.3 — read every tree's delta-coded
/// code lengths, then build each tree's `limit`/`base`/`perm` tables and
/// minimum length. The current length is checked against 1..20 at the top of
/// each unary delta loop, as the reference does: a length that leaves the
/// range is `BadCodeLength` before the next bit is read.
pub fn readCodeLengths(
    comptime Bits: type,
    bits: *Bits,
    buffer: *Buffer,
    alpha_size: usize,
    group_count: u8,
) Errors(Bits)!void {
    assert(alpha_size >= 3);
    assert(alpha_size <= common.max_alpha_size);
    assert(group_count >= 2);
    assert(group_count <= common.n_groups);

    var tree: usize = 0;
    while (tree < group_count) : (tree += 1) {
        var curr: i32 = @intCast(try bits.take(5));
        var symbol: usize = 0;
        while (symbol < alpha_size) : (symbol += 1) {
            while (true) {
                if (curr < 1) return error.BadCodeLength;
                if (curr > common.max_huffman_len) return error.BadCodeLength;
                if (try bits.take(1) == 0) break;
                const delta: u32 = try bits.take(1);
                if (delta == 0) {
                    curr += 1;
                } else {
                    curr -= 1;
                }
            }
            buffer.len[tree][symbol] = @intCast(curr);
        }
    }

    tree = 0;
    while (tree < group_count) : (tree += 1) {
        const lengths = buffer.len[tree][0..alpha_size];
        const range = huffman.lengthRange(lengths);
        huffman.createDecodeTables(
            &buffer.limit[tree],
            &buffer.base[tree],
            &buffer.perm[tree],
            lengths,
            range.min,
            range.max,
            alpha_size,
        );
        buffer.min_lens[tree] = range.min;
    }
}

// ---------------------------------------------------------------------------
// Tests. Spec: C:decompress.c:197-353 (framing, symbol map, selectors, code
// lengths), C:huffman.c:170-200; T §2.2.2-§2.2.3.2. Every test builds its bit
// stream MSB-first with the test-only Packer below.
// ---------------------------------------------------------------------------

/// One shared workspace for the frame tests: 3.6 MiB, too big for a test
/// stack, so it lives in static storage (the codec itself never allocates).
var test_buffer: Buffer = undefined;

/// MSB-first bit packer for the hand-composed test streams.
const Packer = struct {
    bytes: [2600]u8 = @splat(0),
    bit_len: usize = 0,

    fn bits(self: *Packer, value: u32, count: u6) void {
        assert(self.bit_len + count <= self.bytes.len * 8);
        var remaining: u6 = count;
        while (remaining > 0) {
            remaining -= 1;
            const shift: u5 = @intCast(remaining);
            const bit = (value >> shift) & 1;
            if (bit != 0) {
                const bit_shift: u3 = @intCast(7 - self.bit_len % 8);
                self.bytes[self.bit_len / 8] |= @as(u8, 1) << bit_shift;
            }
            self.bit_len += 1;
        }
    }

    fn byteString(self: *Packer, text: []const u8) void {
        assert(self.bit_len % 8 == 0);
        for (text) |byte| {
            self.bits(byte, 8);
        }
    }

    fn slice(self: *const Packer) []const u8 {
        return self.bytes[0 .. (self.bit_len + 7) / 8];
    }
};

test "frame: the stream header accepts levels 1-9 and rejects bad bytes" {
    // C:decompress.c:197-209; T §2.2.2 — BZh then '1'..'9'.
    var packer: Packer = .{};
    var level: u8 = 1;
    while (level <= 9) : (level += 1) {
        packer = .{};
        packer.byteString("BZh");
        packer.bits('0' + level, 8);
        var br: bits_mod.BitReader = .init(packer.slice());
        const header = try readStreamHeader(bits_mod.BitReader, &br);
        try testing.expectEqual(level, header.level);
    }

    const bad = [_][]const u8{ "BZx9", "bzh9", "BZh0", "BZh:", "X" };
    for (bad) |stream| {
        var br: bits_mod.BitReader = .init(stream);
        try testing.expectError(
            error.BadHeader,
            readStreamHeader(bits_mod.BitReader, &br),
        );
    }
    const truncated = [_][]const u8{ "", "B", "BZ", "BZh" };
    for (truncated) |stream| {
        var br: bits_mod.BitReader = .init(stream);
        try testing.expectError(
            error.Truncated,
            readStreamHeader(bits_mod.BitReader, &br),
        );
    }
}

test "frame: the block and end magics dispatch and reject" {
    // C:decompress.c:222-235,588-599 — 0x314159265359 / 0x177245385090.
    const block_bytes = [_]u8{ 0x31, 0x41, 0x59, 0x26, 0x53, 0x59 };
    const end_bytes = [_]u8{ 0x17, 0x72, 0x45, 0x38, 0x50, 0x90 };
    var br_block: bits_mod.BitReader = .init(&block_bytes);
    try testing.expectEqual(
        Magic.block,
        try readMagic(bits_mod.BitReader, &br_block),
    );
    var br_end: bits_mod.BitReader = .init(&end_bytes);
    try testing.expectEqual(
        Magic.end,
        try readMagic(bits_mod.BitReader, &br_end),
    );

    // A wrong first byte is refused at once; a wrong later byte likewise.
    const wrong_first = [_]u8{0x00};
    var br_wrong: bits_mod.BitReader = .init(&wrong_first);
    try testing.expectError(
        error.BadBlockMagic,
        readMagic(bits_mod.BitReader, &br_wrong),
    );
    const wrong_second = [_]u8{ 0x31, 0x00 };
    var br_second: bits_mod.BitReader = .init(&wrong_second);
    try testing.expectError(
        error.BadBlockMagic,
        readMagic(bits_mod.BitReader, &br_second),
    );
    const wrong_end_second = [_]u8{ 0x17, 0x00 };
    var br_end_second: bits_mod.BitReader = .init(&wrong_end_second);
    try testing.expectError(
        error.BadBlockMagic,
        readMagic(bits_mod.BitReader, &br_end_second),
    );

    // Every proper prefix of a valid marker is Truncated.
    for (0..6) |n| {
        var br_b: bits_mod.BitReader = .init(block_bytes[0..n]);
        try testing.expectError(
            error.Truncated,
            readMagic(bits_mod.BitReader, &br_b),
        );
        var br_e: bits_mod.BitReader = .init(end_bytes[0..n]);
        try testing.expectError(
            error.Truncated,
            readMagic(bits_mod.BitReader, &br_e),
        );
    }
}

test "frame: the block header fields and the early origPtr bound" {
    // C:decompress.c:241-264; T §2.2.3.1 — BlockCRC (32), Randomized (1),
    // OrigPtr (24), with `origPtr > 10 + 100000*level` refused early.
    var packer: Packer = .{};
    packer.bits(0x8e9a7706, 32);
    packer.bits(0, 1);
    packer.bits(3, 24);
    var br: bits_mod.BitReader = .init(packer.slice());
    const header = try readBlockHeader(bits_mod.BitReader, &br, 9);
    try testing.expectEqual(@as(u32, 0x8e9a7706), header.block_crc);
    try testing.expect(!header.randomized);
    try testing.expectEqual(@as(u32, 3), header.orig_ptr);

    packer = .{};
    packer.bits(0, 32);
    packer.bits(1, 1);
    packer.bits(0, 24);
    var br_rand: bits_mod.BitReader = .init(packer.slice());
    const rand_header = try readBlockHeader(bits_mod.BitReader, &br_rand, 1);
    try testing.expect(rand_header.randomized);
    try testing.expectEqual(@as(u32, 0), rand_header.orig_ptr);

    // The early limit is inclusive: level 1 allows 100,010 and refuses
    // 100,011.
    const limit = common.earlyOrigPtrLimit(1);
    packer = .{};
    packer.bits(0, 32);
    packer.bits(0, 1);
    packer.bits(limit, 24);
    var br_limit: bits_mod.BitReader = .init(packer.slice());
    const at_limit = try readBlockHeader(bits_mod.BitReader, &br_limit, 1);
    try testing.expectEqual(limit, at_limit.orig_ptr);

    packer = .{};
    packer.bits(0, 32);
    packer.bits(0, 1);
    packer.bits(limit + 1, 24);
    var br_over: bits_mod.BitReader = .init(packer.slice());
    try testing.expectError(
        error.BadOrigPtr,
        readBlockHeader(bits_mod.BitReader, &br_over, 1),
    );

    // The CRC is read as four bytes; fewer than four is Truncated.
    const three = [_]u8{ 0x8e, 0x9a, 0x77 };
    var br_short: bits_mod.BitReader = .init(&three);
    try testing.expectError(
        error.Truncated,
        readBlockHeader(bits_mod.BitReader, &br_short, 9),
    );
}

test "frame: the symbol map collects used bytes ascending" {
    // C:decompress.c:266-284; T §2.2.3.2.1 — group bits then sub-maps.
    var packer: Packer = .{};
    // Groups 0, 6, and 15 set; bytes 0x00, 0x61, 0x62, and 0xff used.
    packer.bits(0x8201, 16);
    packer.bits(0x8000, 16);
    packer.bits(0x6000, 16);
    packer.bits(0x0001, 16);
    var br: bits_mod.BitReader = .init(packer.slice());
    const n_in_use = try readSymbolMap(bits_mod.BitReader, &br, &test_buffer);
    try testing.expectEqual(@as(usize, 4), n_in_use);
    try testing.expectEqualSlices(
        u8,
        &[_]u8{ 0x00, 0x61, 0x62, 0xff },
        test_buffer.mtf[0..n_in_use],
    );

    // An empty group bitmap is BadSymbolMap without reading sub-maps.
    const empty = [_]u8{ 0x00, 0x00 };
    var br_empty: bits_mod.BitReader = .init(&empty);
    try testing.expectError(
        error.BadSymbolMap,
        readSymbolMap(bits_mod.BitReader, &br_empty, &test_buffer),
    );

    // Set groups whose sub-maps are all zero also leave nInUse == 0, after
    // each sub-map has been consumed: 16 sub-maps of two zero bytes.
    packer = .{};
    packer.bits(0xffff, 16);
    for (0..16) |_| packer.bits(0, 16);
    var br_zero: bits_mod.BitReader = .init(packer.slice());
    try testing.expectError(
        error.BadSymbolMap,
        readSymbolMap(bits_mod.BitReader, &br_zero, &test_buffer),
    );
    try testing.expectEqual(@as(u64, 0), br_zero.availableBits());
}

test "frame: selector tables validate, clamp, and inverse-MTF" {
    // C:decompress.c:287-320; T §2.2.3.2.2 — nGroups, nSelectors, unary
    // selectors, inverse MTF over 0..nGroups-1.
    var packer: Packer = .{};
    packer.bits(2, 3); // nGroups = 2
    packer.bits(3, 15); // nSelectors = 3
    packer.bits(0, 1); // selector 0: unary "0" (j = 0)
    packer.bits(0b10, 2); // selector 1: unary "10" (j = 1)
    packer.bits(0, 1); // selector 2: unary "0" (j = 0)
    var br: bits_mod.BitReader = .init(packer.slice());
    const counts = try readSelectors(bits_mod.BitReader, &br, &test_buffer);
    try testing.expectEqual(@as(u8, 2), counts.n_groups);
    try testing.expectEqual(@as(u16, 3), counts.n_selectors);
    // MTF over [0, 1]: raw [0, 1, 0] -> [0, 1, 1].
    try testing.expectEqualSlices(u8, &[_]u8{ 0, 1, 1 }, test_buffer.selectors[0..3]);
    try testing.expectEqual(@as(u64, @intCast(packer.slice().len)), br.bytesConsumed());

    // nGroups below 2 and above 6 is BadTreeCount.
    const too_few = [_]u8{0b001_000_00};
    var br_few: bits_mod.BitReader = .init(&too_few);
    try testing.expectError(
        error.BadTreeCount,
        readSelectors(bits_mod.BitReader, &br_few, &test_buffer),
    );
    const too_many = [_]u8{0b111_000_00};
    var br_many: bits_mod.BitReader = .init(&too_many);
    try testing.expectError(
        error.BadTreeCount,
        readSelectors(bits_mod.BitReader, &br_many, &test_buffer),
    );

    // nSelectors == 0 is BadSelectorCount.
    packer = .{};
    packer.bits(2, 3);
    packer.bits(0, 15);
    var br_zero: bits_mod.BitReader = .init(packer.slice());
    try testing.expectError(
        error.BadSelectorCount,
        readSelectors(bits_mod.BitReader, &br_zero, &test_buffer),
    );

    // A unary value whose count reaches nGroups is BadSelector.
    packer = .{};
    packer.bits(2, 3);
    packer.bits(1, 15);
    packer.bits(0b11, 2);
    var br_bad_sel: bits_mod.BitReader = .init(packer.slice());
    try testing.expectError(
        error.BadSelector,
        readSelectors(bits_mod.BitReader, &br_bad_sel, &test_buffer),
    );

    // More than max_selectors wire selectors: all are read, the first
    // 18,002 stored, and the count clamped (C:decompress.c:291-306, T10).
    packer = .{};
    packer.bits(2, 3);
    packer.bits(common.max_selectors + 1, 15);
    for (0..common.max_selectors + 1) |_| packer.bits(0, 1);
    var br_max: bits_mod.BitReader = .init(packer.slice());
    const clamped = try readSelectors(bits_mod.BitReader, &br_max, &test_buffer);
    try testing.expectEqual(@as(u16, common.max_selectors), clamped.n_selectors);
    try testing.expectEqual(
        @as(u64, @intCast(packer.slice().len)),
        br_max.bytesConsumed(),
    );

    // A bad selector past the clamp is still validated and rejected.
    packer = .{};
    packer.bits(2, 3);
    packer.bits(common.max_selectors + 1, 15);
    for (0..common.max_selectors) |_| packer.bits(0, 1);
    packer.bits(0b11, 2);
    var br_tail: bits_mod.BitReader = .init(packer.slice());
    try testing.expectError(
        error.BadSelector,
        readSelectors(bits_mod.BitReader, &br_tail, &test_buffer),
    );
}

test "frame: delta code lengths build the decode tables" {
    // C:decompress.c:322-353; T §2.2.3.2.3 — initial length 2, delta -1,
    // then +1: lengths [1, 2, 2] in each of two trees.
    var packer: Packer = .{};
    for (0..2) |_| {
        packer.bits(2, 5); // initial length
        packer.bits(0b110, 3); // sym0: "11" (-1) then "0"
        packer.bits(0b100, 3); // sym1: "10" (+1) then "0"
        packer.bits(0b0, 1); // sym2: "0"
    }
    var br: bits_mod.BitReader = .init(packer.slice());
    try readCodeLengths(bits_mod.BitReader, &br, &test_buffer, 3, 2);
    try testing.expectEqualSlices(u8, &[_]u8{ 1, 2, 2 }, test_buffer.len[0][0..3]);
    try testing.expectEqualSlices(u8, &[_]u8{ 1, 2, 2 }, test_buffer.len[1][0..3]);
    try testing.expectEqualSlices(u8, &[_]u8{ 1, 1 }, test_buffer.min_lens[0..2]);

    // The built tables decode the canonical codes: 0, 10, 11.
    var code_bits: bits_mod.BitReader = .init(&[_]u8{0b10_11_0000});
    const first = try huffman.decodeSymbol(
        bits_mod.BitReader,
        &code_bits,
        &test_buffer.limit[0],
        &test_buffer.base[0],
        &test_buffer.perm[0],
        test_buffer.min_lens[0],
        3,
    );
    const second = try huffman.decodeSymbol(
        bits_mod.BitReader,
        &code_bits,
        &test_buffer.limit[0],
        &test_buffer.base[0],
        &test_buffer.perm[0],
        test_buffer.min_lens[0],
        3,
    );
    try testing.expectEqual(@as(u16, 1), first);
    try testing.expectEqual(@as(u16, 2), second);

    // Initial lengths outside 1..20 are BadCodeLength as soon as the 5 bits
    // are read.
    const zero_start = [_]u8{0b00000_000};
    var br_zero: bits_mod.BitReader = .init(&zero_start);
    try testing.expectError(
        error.BadCodeLength,
        readCodeLengths(bits_mod.BitReader, &br_zero, &test_buffer, 3, 2),
    );
    const high_start = [_]u8{0b10101_000}; // 21
    var br_high: bits_mod.BitReader = .init(&high_start);
    try testing.expectError(
        error.BadCodeLength,
        readCodeLengths(bits_mod.BitReader, &br_high, &test_buffer, 3, 2),
    );

    // A delta that leaves 1..20 is caught at the loop top before the next
    // bit: start 1 (00001), then "11" (-1) drops to 0.
    var drop: Packer = .{};
    drop.bits(1, 5);
    drop.bits(0b11, 2);
    var br_drop: bits_mod.BitReader = .init(drop.slice());
    try testing.expectError(
        error.BadCodeLength,
        readCodeLengths(bits_mod.BitReader, &br_drop, &test_buffer, 3, 2),
    );

    // Start 20 (10100), then "10" (+1) reaches 21.
    var rise: Packer = .{};
    rise.bits(20, 5);
    rise.bits(0b10, 2);
    var br_rise: bits_mod.BitReader = .init(rise.slice());
    try testing.expectError(
        error.BadCodeLength,
        readCodeLengths(bits_mod.BitReader, &br_rise, &test_buffer, 3, 2),
    );

    // Length 20 itself is accepted: initial 20 and a terminator per symbol.
    var max_tree: Packer = .{};
    for (0..2) |_| {
        max_tree.bits(20, 5);
        for (0..3) |_| max_tree.bits(0, 1);
    }
    var br_max: bits_mod.BitReader = .init(max_tree.slice());
    try readCodeLengths(bits_mod.BitReader, &br_max, &test_buffer, 3, 2);
    try testing.expectEqualSlices(u8, &[_]u8{ 20, 20, 20 }, test_buffer.len[0][0..3]);
    try testing.expectEqual(@as(u8, 20), test_buffer.min_lens[0]);
}
