//! One bzip2 block's entropy layers and expansion
//! (`C:decompress.c:222-522,565-580`, `C:bzlib.c:536-682,824-836`;
//! T §2.2.1.3-§2.2.1.5, §2.2.3).
//!
//! `read` consumes everything from the block header fields through the
//! end-of-block symbol and prepares the inverse-BWT link table: the symbol
//! stream is decoded through the selector groups in 50-symbol units, MTF
//! and RLE2 expand into `buffer.tt`, and `bwt.setup` builds the links. It
//! writes the block's output only in `emit`, which expands RLE1 lazily:
//! each call fills as much of `target` as the block's remaining bytes
//! provide, keeps the run and randomization state in `buffer.state`, and
//! verifies BlockCRC and folds the combined CRC when the block's last byte
//! has been produced. The streaming reader and the one-shot decoder share
//! exactly this pair.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const fastmem = @import("fastmem");

const bits = @import("bits.zig");
const Buffer = @import("buffer.zig").Buffer;
const State = @import("buffer.zig").State;
const bwt = @import("bwt.zig");
const common = @import("common.zig");
const crc32 = @import("crc32.zig");
const frame = @import("frame.zig");
const huffman = @import("huffman.zig");

/// The block layer's own error names. `frame.Error` already carries the
/// header, map, selector, and code-length names; `huffman.Error` carries
/// `BadHuffmanCode`; `bwt.Error` and this set add the rest.
pub const Error = error{
    /// `C:decompress.c:390-396` — the RLE2 run accumulator reaches 2 MiB.
    BadRunLength,
    /// `C:decompress.c:358,408-427` — the block symbol count reaches
    /// `100000 * level`.
    BlockOverflow,
    /// `C:decompress.c:501-522,565-580` — the inverse-BWT tables or walk
    /// are out of bounds.
    BadBwt,
    /// `C:bzlib.c:536-682,706-804` — RLE1 ends on four equal bytes with no
    /// count byte.
    BadRle,
    /// `C:bzlib.c:824-831` — the block's CRC-32/BZIP2 does not match the
    /// header's BlockCRC.
    WrongBlockChecksum,
};

/// The composed error set for a block read over bit source `Bits`.
pub fn Errors(comptime Bits: type) type {
    return frame.Errors(Bits) || huffman.Error || Error;
}

/// The group/selector cursor for the MTF symbol stream (`C:decompress.c:
/// 74-102`): every 50 symbols, take the next selector and decode with that
/// tree. Running out of selectors is `BadSelector`, as in the reference.
const SymbolReader = struct {
    alpha_size: usize,
    group_no: u32 = 0,
    group_pos: u32 = 0,
    selector: u8 = 0,

    fn next(
        self: *SymbolReader,
        comptime Bits: type,
        bit_source: *Bits,
        buffer: *Buffer,
    ) (frame.Errors(Bits) || huffman.Error)!u16 {
        const state = &buffer.state;
        if (self.group_pos == 0) {
            if (self.group_no >= state.n_selectors) return error.BadSelector;
            const index: usize = @intCast(self.group_no);
            self.selector = buffer.selectors[index];
            self.group_no += 1;
            self.group_pos = common.group_size;
        }
        self.group_pos -= 1;
        assert(@as(u32, self.selector) < state.n_groups);
        return huffman.decodeSymbol(
            Bits,
            bit_source,
            &buffer.limit[self.selector],
            &buffer.base[self.selector],
            &buffer.perm[self.selector],
            buffer.min_lens[self.selector],
            self.alpha_size,
        );
    }
};

/// `C:bzlib_private.h:129-149` — advance the randomized-block schedule and
/// return the mask byte (0 or 1) for this symbol. Exactly the reference's
/// `BZ_RAND_UPD_MASK` followed by `BZ_RAND_MASK`.
pub fn randMask(state: *State) u8 {
    if (state.rand_n_to_go == 0) {
        assert(state.rand_pos < common.r_nums.len);
        state.rand_n_to_go = common.r_nums[@intCast(state.rand_pos)];
        state.rand_pos += 1;
        if (state.rand_pos == common.r_nums.len) state.rand_pos = 0;
    }
    state.rand_n_to_go -= 1;
    return if (state.rand_n_to_go == 1) 1 else 0;
}

/// `C:decompress.c:241-522`; T §2.2.1.3-§2.2.1.5, §2.2.3 — read one block
/// after its 48-bit magic: header fields, symbol map, selector tables, code
/// lengths, the selector-grouped MTF/RLE2 symbol stream into `buffer.tt`,
/// the post-EOB `origPtr` check, and the inverse-BWT link setup. Leaves the
/// block ready for `emit`; writes no output.
pub fn read(
    comptime Bits: type,
    bit_source: *Bits,
    buffer: *Buffer,
    level: u8,
) Errors(Bits)!void {
    const state = &buffer.state;
    state.level = level;
    state.nblock_max = common.blockSize(level);

    const header = try frame.readBlockHeader(Bits, bit_source, level);
    state.stored_block_crc = header.block_crc;
    state.orig_ptr = header.orig_ptr;

    const n_in_use = try frame.readSymbolMap(Bits, bit_source, buffer);
    const alpha_size = n_in_use + 2;
    state.n_in_use = @intCast(n_in_use);
    state.alpha_size = @intCast(alpha_size);

    const counts = try frame.readSelectors(Bits, bit_source, buffer);
    state.n_groups = counts.n_groups;
    state.n_selectors = counts.n_selectors;

    try frame.readCodeLengths(Bits, bit_source, buffer, alpha_size, counts.n_groups);

    // C:decompress.c:357-427 — the MTF/RLE2 symbol stream.
    const eob: u16 = @intCast(n_in_use + 1);
    const nblock_max = state.nblock_max;
    fastmem.set(u32, &buffer.unzftab, 0);
    var reader: SymbolReader = .{ .alpha_size = alpha_size };
    var nblock: u32 = 0;
    var next = try reader.next(Bits, bit_source, buffer);
    while (next != eob) {
        if (next == common.runa or next == common.runb) {
            // C:decompress.c:385-404 — RUNA/RUNB binary numeral, LSB symbol
            // first; N doubles and the 2 MiB guard fires before it can wrap.
            var es: i32 = -1;
            var weight: u32 = 1;
            while (true) {
                if (weight >= common.max_run_length) return error.BadRunLength;
                const term: i32 = @intCast(weight);
                if (next == common.runa) {
                    es += term;
                } else {
                    es += term * 2;
                }
                weight *= 2;
                next = try reader.next(Bits, bit_source, buffer);
                if (next != common.runa and next != common.runb) break;
            }
            es += 1;
            assert(es >= 0);
            const run: u32 = @intCast(es);
            if (run > nblock_max - nblock) return error.BlockOverflow;
            const byte = buffer.mtf[0];
            buffer.unzftab[byte] += run;
            var k: u32 = 0;
            while (k < run) : (k += 1) buffer.tt[nblock + k] = byte;
            nblock += run;
            continue;
        }
        // C:decompress.c:405-490 — MTF index `symbol - 1`, moved to front.
        if (nblock >= nblock_max) return error.BlockOverflow;
        const index: usize = @intCast(next - 1);
        assert(index >= 1);
        assert(index < n_in_use);
        const byte = buffer.mtf[index];
        var k = index;
        while (k > 0) : (k -= 1) buffer.mtf[k] = buffer.mtf[k - 1];
        buffer.mtf[0] = byte;
        buffer.unzftab[byte] += 1;
        buffer.tt[nblock] = byte;
        nblock += 1;
        next = try reader.next(Bits, bit_source, buffer);
    }

    // C:decompress.c:497-498 — the real origPtr bound after EOB.
    if (state.orig_ptr >= nblock) return error.BadOrigPtr;
    state.nblock = nblock;
    state.nblock_used = 0;
    state.block_crc = crc32.initial;
    state.rand_n_to_go = 0;
    state.rand_pos = 0;
    state.setRle(0, 0, 0, false, header.randomized);
    try bwt.setup(buffer);
}

/// What one `emit` call produced.
pub const Emitted = struct {
    /// Bytes written into `target`.
    written: usize,
    /// The block's output is complete, its CRC verified, and its combined
    /// CRC folded into `state.combined_crc`.
    done: bool,
};

/// `C:bzlib.c:536-682,706-804,824-836`; T §2.2.1.1, §2.2.1.2, §2.2.3.1 —
/// expand the block's inverse-BWT walk through the unmask schedule and
/// RLE1 into `target`, resuming from `buffer.state` on the next call.
///
/// Writes at most `target.len` bytes and never past the block's decoded
/// output. When every BWT symbol has been consumed and the last run is
/// flushed, verifies BlockCRC and folds the combined CRC, returning
/// `done = true`; a block that ends on four equal bytes with no count byte
/// is `BadRle`, and a CRC mismatch is `WrongBlockChecksum` (returned after
/// the bytes produced so far are in `target`; a caller must not use a
/// failed block's bytes). `target` may be empty to poll completion.
pub fn emit(buffer: *Buffer, target: []u8) Error!Emitted {
    const state = &buffer.state;
    const randomized = state.randomized();
    var written: usize = 0;
    var crc = state.block_crc;
    defer state.block_crc = crc;

    while (true) {
        // 1. Flush the count byte's extra copies.
        const left = state.repeatLeft();
        if (left > 0) {
            if (written == target.len) return .{ .written = written, .done = false };
            const count: usize = @min(@as(usize, left), target.len - written);
            const byte = state.repeatByte();
            fastmem.set(u8, target[written..][0..count], byte);
            crc = crc32.update(crc, target[written..][0..count]);
            written += count;
            state.setRepeatLeft(left - @as(u8, @intCast(count)));
            if (state.repeatLeft() > 0) return .{ .written = written, .done = false };
        }

        // 2. Every BWT symbol consumed: the run state must be closed, then
        //    the block's checksum is checked.
        if (state.nblock_used == state.nblock) {
            if (state.expectCount()) return error.BadRle;
            const calculated = crc32.final(crc);
            if (calculated != state.stored_block_crc) return error.WrongBlockChecksum;
            state.combined_crc = crc32.fold(state.combined_crc, calculated);
            return .{ .written = written, .done = true };
        }

        // 3. One more BWT symbol. A count byte emits no byte of its own, so
        //    it is still consumed when the target is full: a four-run at the
        //    very end may have count 0 and complete the block on the exact
        //    cap. Any literal needs room first.
        if (!state.expectCount() and written == target.len) {
            return .{ .written = written, .done = false };
        }
        var byte = try bwt.readSymbol(buffer);
        if (randomized) byte ^= randMask(state);

        if (state.expectCount()) {
            // C:bzlib.c:585-586 — the count byte: 4 + count copies total,
            // of which the four equal bytes were emitted already.
            state.setRle(byte, state.repeatByte(), 0, false, randomized);
            continue;
        }

        target[written] = byte;
        written += 1;
        crc = crc32.update(crc, target[written - 1 ..][0..1]);

        const run_len = state.runLen();
        if (run_len > 0 and byte == state.repeatByte()) {
            const next_run = run_len + 1;
            if (next_run == 4) {
                // Four equal bytes: the next symbol is the count byte.
                state.setRle(0, byte, 0, true, randomized);
            } else {
                state.setRle(0, byte, next_run, false, randomized);
            }
        } else {
            state.setRle(0, byte, 1, false, randomized);
        }
    }
}

// ---------------------------------------------------------------------------
// Tests. Spec: C:decompress.c:222-522,565-580, C:bzlib.c:536-682,824-836,
// C:huffman.c:170-200; T §2.2.1-§2.2.3. The streams are ported from
// dsnet/compress (BSD-3-Clause, `D:reader_test.go`) or Go compress/bzip2
// (BSD-3-Clause); expected outputs are verified against libbz2 1.0.8.
// ---------------------------------------------------------------------------

/// Static workspace for the block tests, shared like the frame tests'.
var test_buffer: Buffer = undefined;

/// The block-pipeline error set of `decodeTestStream`.
const TestError = bits.Error || frame.Error || huffman.Error || Error ||
    error{ WrongStreamChecksum, BufferTooSmall };

/// Decode one whole stream through the D3 layers (header, magic, block,
/// footer) to pin the block pipeline before the public one-shot surface
/// exists in slice D4. The target must hold the exact output.
fn decodeTestStream(source: []const u8, target: []u8) TestError!usize {
    var br: bits.BitReader = .init(source);
    const header = try frame.readStreamHeader(bits.BitReader, &br);
    test_buffer.state.combined_crc = 0;
    var pos: usize = 0;
    while (true) {
        switch (try frame.readMagic(bits.BitReader, &br)) {
            .block => {
                try read(bits.BitReader, &br, &test_buffer, header.level);
                const out = try emit(&test_buffer, target[pos..]);
                pos += out.written;
                if (!out.done) return error.BufferTooSmall;
            },
            .end => {
                const stored = try frame.readCombinedCrc(bits.BitReader, &br);
                if (stored != test_buffer.state.combined_crc) return error.WrongStreamChecksum;
                return pos;
            },
        }
    }
}

fn hex(comptime text: []const u8) [text.len / 2]u8 {
    @setEvalBranchQuota(100_000);
    comptime assert(text.len % 2 == 0);
    var bytes: [text.len / 2]u8 = undefined;
    for (&bytes, 0..) |*byte, i| {
        byte.* = std.fmt.parseInt(u8, text[i * 2 ..][0..2], 16) catch unreachable;
    }
    return bytes;
}

test "block: HelloWorld decodes through the whole layer stack" {
    // D:reader_test.go HelloWorld (verified with libbz2 1.0.8 and the CLI):
    // "Hello, world!".
    const stream = hex(
        "425a68393141592653598e9a7706000001958060040040060490802000220346210030b041e4b21f3f" ++
            "1772453850908e9a7706",
    );
    var target: [32]u8 = undefined;
    const n = try decodeTestStream(&stream, &target);
    try testing.expectEqualStrings("Hello, world!", target[0..n]);
}

test "block: two blocks in one stream fold the combined CRC" {
    // D:reader_test.go HelloWorld2B — "Hello, world!" twice; combined CRC
    // 0x93ae990b is the fold of two 0x8e9a7706 block CRCs.
    const stream = hex(
        "425a68393141592653598e9a7706000001958060040040060490802000220346210030b041e4b21f3f" ++
            "3141592653598e9a7706000001958060040040060490802000220346210030b041e4b21f3f" ++
            "17724538509093ae990b",
    );
    var target: [64]u8 = undefined;
    const n = try decodeTestStream(&stream, &target);
    try testing.expectEqualStrings("Hello, world!Hello, world!", target[0..n]);
}

test "block: RLE1 counts at the reference's boundaries" {
    // D:reader_test.go RLE1-1..5; T §2.2.1.1 — count 255 gives 259 bytes,
    // count 0 gives 4, a missing count after four equal bytes is BadRle, and
    // a literal tail of 1..3 bytes after a run is accepted.
    const rle1_1 = hex(
        "425a6831314159265359e1fac4400000000400a0000000a0002127a8202b8bb9229c284870fd622000",
    );
    const rle1_2 = hex(
        "425a6831314159265359e16e657100000244004000200020002127a820538bb9229c284870b732b880",
    );
    const rle1_3 = hex(
        "425a6831314159265359e16e6571000001840020002000211846e0bb9229c284870b732b88",
    );
    const rle1_4 = hex(
        "425a6831314159265359f59a903a000004c40040002000200020a9a082138bb9229c28487acd481d00",
    );
    const rle1_5 = hex(
        "425a6831314159265359f59a903a000002440020002000200021b6a0814e2ee48a70a121eb352074",
    );
    var target: [300]u8 = undefined;
    try testing.expectEqual(@as(usize, 259), try decodeTestStream(&rle1_1, &target));
    try testing.expectEqual(@as(u8, 'A'), target[0]);
    try testing.expectEqual(@as(u8, 'A'), target[258]);
    try testing.expectEqual(@as(usize, 4), try decodeTestStream(&rle1_2, &target));
    try testing.expectEqualStrings("AAAA", target[0..4]);
    try testing.expectError(error.BadRle, decodeTestStream(&rle1_3, &target));
    try testing.expectEqual(@as(usize, 8), try decodeTestStream(&rle1_4, &target));
    try testing.expectEqualStrings("AAAAAAAA", target[0..8]);
    try testing.expectEqual(@as(usize, 8), try decodeTestStream(&rle1_5, &target));
    try testing.expectEqualStrings("AAAAAAAA", target[0..8]);
}

test "block: RLE2 runs, the block cap, and the 2 MiB guard" {
    // D:reader_test.go RLE2-1/2/6; C:decompress.c:385-427 — a level-1 block
    // of 100,000 'a' symbols expands to 2,020,000 bytes (each 5 symbols
    // 4 + count 0x61); one symbol more is BlockOverflow; 32 run symbols
    // trip the 2 MiB guard.
    const rle2_1 = hex(
        "425a68313141592653596b4f087c00000001003000200020a408209282e2ee48a70a120d69e10f80",
    );
    const rle2_2 = hex(
        "425a6831314159265359d175ea9d00000001003000200020a408109282e2ee48a70a121a2ebd53a0",
    );
    const rle2_6 = hex(
        "425a68313141592653596b4f087c00000001003000200020a4080000000038bb9229c284835a7843e0",
    );
    // The valid 100,000-symbol block, drained in 4 KiB chunks through the
    // resumable emit: every byte is 'a' and the total is 2,020,000.
    var br: bits.BitReader = .init(&rle2_1);
    const header = try frame.readStreamHeader(bits.BitReader, &br);
    try testing.expectEqual(
        frame.Magic.block,
        try frame.readMagic(bits.BitReader, &br),
    );
    test_buffer.state.combined_crc = 0;
    try read(bits.BitReader, &br, &test_buffer, header.level);
    var chunk: [4096]u8 = undefined;
    var total: usize = 0;
    while (true) {
        const out = try emit(&test_buffer, &chunk);
        for (chunk[0..out.written]) |byte| try testing.expectEqual(@as(u8, 'a'), byte);
        total += out.written;
        if (out.done) break;
        try testing.expect(out.written > 0);
    }
    try testing.expectEqual(@as(usize, 2_020_000), total);

    var tiny: [16]u8 = undefined;
    try testing.expectError(error.BlockOverflow, decodeTestStream(&rle2_2, &tiny));
    try testing.expectError(error.BadRunLength, decodeTestStream(&rle2_6, &tiny));
}

test "block: degenerate trees decode as libbzip2 does" {
    // D:reader_test.go PrefixTrees1/2/3; T §2.2.3.2.3, Appendix B — the
    // over-subscribed and under-subscribed trees decode their valid
    // patterns byte-exact; the invalid symbol pattern is refused at the
    // 20-bit cap.
    const prefix_trees_1 = hex(
        "425a6831314159265359952735b900000008007fe0200022b030100307579bc0a705dc914e14242" ++
            "549cd6e40",
    );
    const prefix_trees_2 = hex(
        "425a683131415926535958fdd3b000000008007fe02000228630100300797bed2c7a82ee48a70a1" ++
            "20b1fba7600",
    );
    const prefix_trees_3 = hex(
        "425a683131415926535958fdd3b000000008007fe02000228630100300797bed2c7af82ee48a70a1" ++
            "20b1fba760",
    );
    var target: [32]u8 = undefined;
    var n = try decodeTestStream(&prefix_trees_1, &target);
    try testing.expectEqualStrings("03791589269", target[0..n]);
    n = try decodeTestStream(&prefix_trees_2, &target);
    try testing.expectEqualStrings("071876222607", target[0..n]);
    try testing.expectError(error.BadHuffmanCode, decodeTestStream(&prefix_trees_3, &target));
}

test "block: a non-reversible BWT decodes nblock bytes without a bijection check" {
    // D:reader_test.go NonReversibleBWT; T11 — the reference accepts a
    // hand-built cycle and emits 404 'a's; no bijectivity check is added.
    const stream = hex(
        "425a68363141592653590100758800000001003000200021b6a08362222717724538509001007588",
    );
    var target: [404]u8 = undefined;
    const n = try decodeTestStream(&stream, &target);
    try testing.expectEqual(@as(usize, 404), n);
    for (target[0..n]) |byte| try testing.expectEqual(@as(u8, 'a'), byte);
}

test "block: a randomized block unmasks by the reference schedule" {
    // C:bzlib_private.h:129-149; T §2.2.3.1 (flag 1) — a hand-built level-1
    // randomized stream (verified against libbz2 1.0.8 through python's
    // bz2): the 700-byte plaintext is LCG-chosen over ten letters, its
    // RLE1 stream is XOR-masked at rNums symbol 618, BWT'd, and Huffman
    // coded with fixed 4-bit lengths. Decoding unmasks and restores it.
    const stream = hex(
        "425a6831314159265359e2552f988000e301003ff02001c000100008001412841040e448" ++
            "a808a60484044a68a0a486a6a88a812480a4c6868624c0666884aa40a4404a8d24532864" ++
            "246446048449446428a66808640088aa448668a80480aaa6841340452406406052804467" ++
            "46888aaaa6668a6660428444446406404a8244404680f31254404840660a6a686aa660a2" ++
            "466aa42a4646848a064a6aaa4606a684044a04891244327484614a6a86840440840aaa84" ++
            "40666a4680846aa60a28a4a0a406408690101520894a808aa0a8a2488a8a2668644a26a0" ++
            "86a048046666660aa0604844648406aaaef0044554a48a648806aa0a8a48886606880406" ++
            "a4806a4066a4a644a68a8864444a2a04860448aa410f40540540a88466080a86888a0a06" ++
            "4aa80a46808aa8a48a884a4664a68a404a80a0a68a846a68a08af454474880540464a408" ++
            "68448a0420a28a680844446080648a84692f3466444408744a4a4880644082a40a068446" ++
            "046444440a86a408a660b62ee48a70a121c4aa5f30",
    );
    var expected: [700]u8 = undefined;
    const alphabet = "abcdefghij";
    var x: u32 = 12345;
    var len: usize = 0;
    while (len < expected.len) {
        x = (x *% 1103515245 +% 12345) & 0x7fffffff;
        const byte = alphabet[x % alphabet.len];
        if (len >= 3 and
            expected[len - 1] == byte and
            expected[len - 2] == byte and
            expected[len - 3] == byte)
        {
            continue;
        }
        expected[len] = byte;
        len += 1;
    }
    var target: [700]u8 = undefined;
    const n = try decodeTestStream(&stream, &target);
    try testing.expectEqual(@as(usize, 700), n);
    try testing.expectEqualSlices(u8, &expected, &target);
}

test "block: the randomized mask follows the reference schedule" {
    // C:bzlib_private.h:129-149, C:randtable.c:26 — rNToGo/rTPos schedule:
    // load rNums[0] = 619, then decrement; the mask is 1 exactly on the
    // symbol whose update leaves rNToGo == 1 (the 618th symbol), and the
    // next reload wraps at 512.
    var state: State = undefined;
    state.rand_n_to_go = 0;
    state.rand_pos = 0;
    var ones: usize = 0;
    var first_one: usize = 0;
    for (0..1000) |i| {
        const mask = randMask(&state);
        if (mask != 0) {
            ones += 1;
            if (first_one == 0) first_one = i + 1;
        }
    }
    try testing.expectEqual(@as(usize, 618), first_one);
    try testing.expectEqual(@as(usize, 1), ones);
    // Two reloads in 1000 updates: rNums[0] at #1 and rNums[1] at #620.
    try testing.expectEqual(@as(u32, 2), state.rand_pos);
}
