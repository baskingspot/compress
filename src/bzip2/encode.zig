//! The one-shot bzip2 encoder: `compress` and `compressBuffered` write one
//! stream — header, blocks, end marker, combined CRC, zero padding — into a
//! caller-owned buffer, with no heap allocation.
//!
//! Levels 1 through 9 are the libbzip2 1.0.8 algorithm; the output is
//! byte-identical to `bzip2 -<level> -c` and Python `bz2.compress` at every
//! level (`docs/specs/README.md` records the absent spec; libbzip2 1.0.8 is
//! the contract). The block transforms live in `encode_bwt.zig` and
//! `encode_huffman.zig`; the streaming `Writer` in `Writer.zig` drives the
//! same `driver` state machine over the same `Buffer`.
//!
//! The encoder buffer is fixed at the level-9 envelope, 7,518,052 bytes:
//! `ptr` (BWT order, then the block bit scratch), `work` (RLE1 block bytes,
//! sort quadrant/eclass, MTF symbols), `ftab` (2-byte frequency table),
//! `State` (the reference `EState` arrays and scalars), a 4,096-byte staging
//! region for the streaming writer, and the reserve that pins the envelope.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const fastmem = @import("fastmem");
const fixtures = @import("fixtures");

const internal = @import("../internal/root.zig");
const sentinel = internal.sentinel;
const repeat = @import("../repeat.zig");
const common = @import("common.zig");
const crc32 = @import("crc32.zig");
const decode = @import("decode.zig");
const encode_bwt = @import("encode_bwt.zig");
const encode_huffman = @import("encode_huffman.zig");
const golden = @import("golden.zig");

/// The compression levels, 1 through 9: `blockSize100k = L` sets the block
/// capacity `100000 * L` symbols and the encoder's flush threshold
/// `100000 * L - 19` (`C:bzlib.c:194`). Every level is the same algorithm,
/// byte-identical to `bzip2 -<L> -c`.
pub const Level = enum(u8) {
    @"1" = 1,
    @"2" = 2,
    @"3" = 3,
    @"4" = 4,
    @"5" = 5,
    @"6" = 6,
    @"7" = 7,
    @"8" = 8,
    @"9" = 9,

    /// The level for a numeric CLI value, or `null` outside 1..9. Use this
    /// at a boundary where the number comes from outside the type system; a
    /// literal needs no conversion.
    pub fn fromInt(number: u8) ?Level {
        return std.enums.fromInt(Level, number);
    }
};

/// `compress`, `compressBuffered`, `Writer.init`, and `Writer.streamAll`
/// options.
// ast-grep-ignore: public-struct-field-default -- options bag: call sites override one knob
pub const Options = struct {
    /// The compression level. `.{}` is level 9, the CLI and Python default.
    level: Level = .@"9",
};

/// Everything the one-shot encode reports: `target` cannot hold the stream.
pub const Error = error{
    /// `target` cannot hold the stream. `BufferTooSmall` is returned before
    /// any write past `target`; earlier bytes are unspecified.
    BufferTooSmall,
};

/// The streaming writer's staging size inside `encode.Buffer` (the embedded
/// `Io.Writer` buffer region).
pub const staging_len: usize = 4096;
/// The unused tail of the fixed 7,518,052-byte level-9 envelope, kept
/// explicit so `@sizeOf(Buffer)` is pinned.
pub const reserve_len: usize = 140;

/// The per-stream encoder state: the reference `EState`'s block arrays and
/// scalars, carried across blocks (RLE1 pending run, CRCs, block number, and
/// the bit accumulator).
const State = struct {
    huffman: encode_huffman.Tables,
    in_use: [256]bool,
    unseq_to_seq: [256]u8,
    mtf_freq: [common.max_alpha_size]i32,
    rle: encode_bwt.Rle1,
    /// `C:compress.c:37-89` — the bit writer's persistent accumulator
    /// (`bsBuff`, `bsLive`); the reference resets it only on block 1 and
    /// carries pending bits across block boundaries.
    bs_buff: u32,
    bs_live: i32,
    orig_ptr: u32,
    nblock: u32,
    nblock_max: u32,
    n_in_use: u32,
    n_mtf: u32,
    block_crc: u32,
    combined_crc: u32,
    block_no: u32,
    level: u32,
};

/// The caller-owned encoder workspace: 7,518,052 bytes, the level-9 envelope
/// (`8 * 100000 * 9 + 318,052`; the reference's `arr1` + `arr2` + `ftab` +
/// `EState`). It is also `Writer.Buffer`. Contents are unspecified after a
/// call; no initialization is needed before `compressBuffered` or
/// `Writer.init`.
pub const Buffer = struct {
    /// The BWT sorted order (the reference's `arr1`): `ptr[0..nblock]`
    /// during the sort and MTF generation, then the block's compressed
    /// bit-output scratch (`C:compress.c:605`).
    ptr: [common.max_block_size]u32,
    /// The reference's `arr2` bytes (3,600,136): the RLE1 block bytes with
    /// their 34-byte sort overshoot tail at offset 0, the `u16` sort
    /// quadrant at the even-aligned `nblock + 34` (or fallbackSort's `u32`
    /// `eclass` array over the same words), and the `u16` MTF symbol list at
    /// that same offset during MTF/Huffman coding.
    work: [common.max_block_size + encode_bwt.overshoot]u32,
    /// The 2-byte frequency table (`ftab[65537]`).
    ftab: [65537]u32,
    state: State,
    /// The streaming writer's `Io.Writer` staging region.
    staging: [staging_len]u8,
    /// Unused tail of the fixed level-9 envelope.
    reserve: [reserve_len]u8,
};

comptime {
    assert(@sizeOf(State) == 51_532);
    assert(@sizeOf(Buffer) == 7_518_052);
}

/// The largest stream `compressBuffered` can write for an `input_len`-byte
/// input: a provable bound independent of the level (the note's §5.1
/// derivation).
///
/// RLE1 output symbols `S <= n + n/4`; each block carries at most 17 bits
/// per Huffman symbol (the encoder's cap, `C:compress.c:447-451,488`), the
/// selector list is bounded by 6 bits per 50-symbol group (inside the 18
/// bits/symbol term), each block's header, symbol map, and tree description
/// fit 52,000 bits, and the stream header and footer are 112 bits; +7 rounds
/// up to whole bytes. Blocks are counted with the level-1 minimum non-final
/// block of 99,981 symbols, so the same bound covers every level. It returns
/// 14 for the empty input (the empty stream's exact size).
pub fn maxCompressedLength(input_len: usize) usize {
    const symbols = input_len + input_len / 4;
    const blocks: usize = if (symbols == 0) 0 else symbols / 99_981 + 1;
    const bits = 18 * (symbols + blocks) + 52_000 * blocks + 112 + 7;
    return bits / 8;
}

/// The encoder's internal driver, reachable under `encode` for `Writer.zig`
/// and the tests; callers use `compress` and `compressBuffered` above.
pub const driver = struct {
    /// Initialize `buffer` for a new stream at `options.level` (the
    /// reference's `BZ2_bzCompressInit` + `prepare_new_block`).
    pub fn init(buffer: *Buffer, options: Options) void {
        const state = &buffer.state;
        const level_byte: u8 = @backingInt(options.level);
        assert(level_byte >= 1);
        assert(level_byte <= 9);
        state.level = level_byte;
        state.nblock_max = common.blockSize(level_byte) - 19;
        state.combined_crc = 0;
        state.block_no = 0;
        state.rle = encode_bwt.Rle1.init();
        state.bs_buff = 0;
        state.bs_live = 0;
        state.n_in_use = 0;
        state.n_mtf = 0;
        state.orig_ptr = 0;
        prepareBlock(state);
    }

    /// True when the current block reached `nblockMAX` and must be emitted
    /// before another byte is fed (`C:bzlib.c:288-329,382-398`).
    pub fn blockDue(buffer: *const Buffer) bool {
        return buffer.state.nblock >= buffer.state.nblock_max;
    }

    /// Feed one original byte into RLE1 (`ADD_CHAR_TO_BLOCK`). The caller
    /// must have emitted any due block first.
    pub fn feedByte(buffer: *Buffer, byte: u8) void {
        const state = &buffer.state;
        assert(state.nblock < state.nblock_max);
        state.rle.feed(
            byte,
            blockBytes(buffer),
            &state.nblock,
            &state.block_crc,
            &state.in_use,
        );
        assert(state.nblock <= common.max_block_size);
    }

    /// `flush_RL` (`C:bzlib.c:343-348`): commit the pending RLE1 run to the
    /// current block. Called only at stream finish.
    pub fn flushRle(buffer: *Buffer) void {
        const state = &buffer.state;
        state.rle.flushPending(
            blockBytes(buffer),
            &state.nblock,
            &state.block_crc,
            &state.in_use,
        );
        assert(state.nblock <= common.max_block_size);
    }

    /// `prepare_new_block` (`C:bzlib.c:149-159`): reset the block buffer,
    /// raw CRC, and used-byte map, and advance the block number. The
    /// pending RLE1 run, bit accumulator, and combined CRC carry over.
    pub fn prepareNextBlock(buffer: *Buffer) void {
        prepareBlock(&buffer.state);
    }

    /// `BZ2_compressBlock` (`C:compress.c:602-667`): emit the current block
    /// (when it has symbols) and, when `is_last`, the stream header (first
    /// block only) and footer with zero padding. Returns the block's
    /// complete output bytes in `Buffer.ptr`'s byte view; the slice is valid
    /// until the next `emitBlock` call. The caller writes it out and then
    /// calls `prepareNextBlock` for a non-last block.
    pub fn emitBlock(buffer: *Buffer, is_last: bool) []const u8 {
        const state = &buffer.state;
        const nblock = state.nblock;
        assert(nblock > 0 or is_last);

        var stored_crc: u32 = 0;
        if (nblock > 0) {
            // C:compress.c:606-608 — finalise the block CRC and fold it into
            // the combined CRC before sorting.
            stored_crc = crc32.final(state.block_crc);
            state.combined_crc = crc32.fold(state.combined_crc, stored_crc);

            const n: usize = @intCast(nblock);
            state.orig_ptr = encode_bwt.blockSort(
                buffer.ptr[0..n],
                blockBytes(buffer),
                buffer.work[0..n],
                quadrantSlice(buffer, nblock),
                &buffer.ftab,
                nblock,
                encode_bwt.default_work_factor,
            );

            const mtf = mtfValues(buffer, nblock);
            const result = encode_bwt.generateMtfValues(
                buffer.ptr[0..n],
                blockBytes(buffer)[0..n],
                &state.in_use,
                &state.unseq_to_seq,
                mtf,
                &state.mtf_freq,
            );
            state.n_mtf = result.n_mtf;
            state.n_in_use = result.n_in_use;
        }

        // C:compress.c:610-667 — the bit writer over the per-block scratch.
        // `ptr`'s bytes are free now that MTF has read the sorted order.
        var bw: encode_huffman.BitWriter = .init(ptrBytes(buffer));
        bw.buff = state.bs_buff;
        bw.live = state.bs_live;
        if (state.block_no == 1) {
            // C:compress.c:622-628 — bsInitWrite on the first block, then
            // the four-byte stream header.
            bw.buff = 0;
            bw.live = 0;
            bw.writeByte('B');
            bw.writeByte('Z');
            bw.writeByte('h');
            bw.writeByte('0' + @as(u8, @intCast(state.level)));
        }

        if (nblock > 0) {
            // C:compress.c:632-648 — block magic, BlockCRC, randomized bit 0,
            // 24-bit origPtr.
            bw.writeByte(0x31);
            bw.writeByte(0x41);
            bw.writeByte(0x59);
            bw.writeByte(0x26);
            bw.writeByte(0x53);
            bw.writeByte(0x59);
            bw.writeU32(stored_crc);
            bw.write(1, 0);
            bw.write(24, state.orig_ptr);
            encode_huffman.sendMtfValues(
                &state.huffman,
                mtfValues(buffer, nblock),
                state.n_mtf,
                state.n_in_use,
                &state.mtf_freq,
                &state.in_use,
                &bw,
            );
        }

        if (is_last) {
            // C:compress.c:655-665 — end marker, combined CRC, zero padding.
            bw.writeByte(0x17);
            bw.writeByte(0x72);
            bw.writeByte(0x45);
            bw.writeByte(0x38);
            bw.writeByte(0x50);
            bw.writeByte(0x90);
            bw.writeU32(state.combined_crc);
            bw.finish();
        }

        state.bs_buff = bw.buff;
        state.bs_live = bw.live;
        return bw.bytes[0..bw.len];
    }

    /// The `Io.Writer` staging slice inside `buffer`.
    pub fn staging(buffer: *Buffer) []u8 {
        return &buffer.staging;
    }
};

/// `prepare_new_block` (`C:bzlib.c:149-159`).
fn prepareBlock(state: *State) void {
    state.nblock = 0;
    state.block_crc = crc32.initial;
    for (&state.in_use) |*flag| flag.* = false;
    state.block_no += 1;
}

/// The block byte view: the first `max_block_size + overshoot` bytes of the
/// `work` region (the RLE1 block plus its sort comparison tail).
fn blockBytes(buffer: *Buffer) []u8 {
    const raw: [*]u8 = @ptrCast(&buffer.work);
    return raw[0 .. common.max_block_size + encode_bwt.overshoot];
}

/// `C:blocksort.c:1049-1052` — the quadrant starts at the even-aligned
/// `nblock + BZ_N_OVERSHOOT` byte offset inside the work region.
fn quadrantOffset(nblock: u32) usize {
    var offset: usize = @as(usize, nblock) + encode_bwt.overshoot;
    if ((offset & 1) != 0) offset += 1;
    return offset;
}

fn quadrantSlice(buffer: *Buffer, nblock: u32) []u16 {
    const offset_words = quadrantOffset(nblock) / 2;
    const raw: [*]u16 = @ptrCast(&buffer.work);
    const len: usize = @as(usize, nblock) + encode_bwt.overshoot;
    assert(offset_words + len <= @sizeOf(@TypeOf(buffer.work)) / 2);
    return raw[offset_words..][0..len];
}

fn mtfValues(buffer: *Buffer, nblock: u32) []u16 {
    const offset_words = quadrantOffset(nblock) / 2;
    const raw: [*]u16 = @ptrCast(&buffer.work);
    const len: usize = @as(usize, nblock) + 1;
    assert(offset_words + len <= @sizeOf(@TypeOf(buffer.work)) / 2);
    return raw[offset_words..][0..len];
}

fn ptrBytes(buffer: *Buffer) []u8 {
    const raw: [*]u8 = @ptrCast(&buffer.ptr);
    return raw[0..@sizeOf(@TypeOf(buffer.ptr))];
}

/// One-shot encode: one bzip2 stream, header through last byte. `target` is
/// a cap; the return value is the compressed length (at most
/// `maxCompressedLength(source.len)`). Nothing is allocated, and no byte
/// past the returned length is written.
///
/// The output is byte-identical to `bzip2 -<level> -c` and Python
/// `bz2.compress` at `options.level` for every input, including the empty
/// input (the 14-byte empty stream). `target` too small fails
/// `error.BufferTooSmall` before the write that would pass its end.
///
/// Stack: this convenience form carries the 7,518,052-byte `Buffer` on the
/// stack, so give encoding threads more than 8 MiB of stack. Use
/// `compressBuffered` with a caller-placed `Buffer` to keep it off the
/// thread.
pub fn compress(source: []const u8, target: []u8, options: Options) Error!usize {
    var buffer: Buffer = undefined;
    return compressBuffered(source, target, &buffer, options);
}

/// `compress` over a caller-placed `Buffer` instead of the stack; the result
/// is the same. `buffer`'s contents are unspecified after the call.
pub fn compressBuffered(
    source: []const u8,
    target: []u8,
    buffer: *Buffer,
    options: Options,
) Error!usize {
    driver.init(buffer, options);
    var out_len: usize = 0;
    for (source) |byte| {
        if (driver.blockDue(buffer)) {
            const bytes = driver.emitBlock(buffer, false);
            try appendTarget(target, &out_len, bytes);
            driver.prepareNextBlock(buffer);
        }
        driver.feedByte(buffer, byte);
    }
    if (driver.blockDue(buffer)) {
        const bytes = driver.emitBlock(buffer, false);
        try appendTarget(target, &out_len, bytes);
        driver.prepareNextBlock(buffer);
    }
    driver.flushRle(buffer);
    const bytes = driver.emitBlock(buffer, true);
    try appendTarget(target, &out_len, bytes);
    return out_len;
}

fn appendTarget(target: []u8, out_len: *usize, bytes: []const u8) Error!void {
    if (bytes.len > target.len - out_len.*) return error.BufferTooSmall;
    fastmem.copy(u8, target[out_len.*..][0..bytes.len], bytes);
    out_len.* += bytes.len;
}

// ---------------------------------------------------------------------------
// Tests. Spec: C:compress.c (block and stream emission), C:bzlib.c (RLE1 and
// block framing), T §2.2. Every pinned stream was produced by libbzip2 1.0.8
// (the CLI / Python bz2, whose bytes agree). The encode target's tail past
// the returned length is checked with the sentinel.
// ---------------------------------------------------------------------------

/// The shared test workspace: 7.5 MiB, too large for a test stack.
var test_buffer: Buffer = undefined;

/// MSB-first hex decoding at comptime for the embedded reference streams.
fn hex(comptime text: []const u8) [text.len / 2]u8 {
    @setEvalBranchQuota(100_000);
    comptime assert(text.len % 2 == 0);
    var bytes: [text.len / 2]u8 = undefined;
    for (&bytes, 0..) |*byte, i| {
        byte.* = std.fmt.parseInt(u8, text[i * 2 ..][0..2], 16) catch unreachable;
    }
    return bytes;
}

/// Encode `plain` at `level` into a sentinel-filled target with slack and
/// check the exact stream and that the tail past the returned length is
/// untouched.
fn expectEncode(level: Level, plain: []const u8, want: []const u8) !void {
    const guard_len = 32;
    const target = try testing.allocator.alloc(u8, want.len + guard_len);
    defer testing.allocator.free(target);
    sentinel.fill(target);
    const n = try compressBuffered(
        plain,
        target,
        &test_buffer,
        .{ .level = level },
    );
    try testing.expectEqual(want.len, n);
    try testing.expectEqualSlices(u8, want, target[0..n]);
    try sentinel.expect(target, n);
}

test "encode: levels, the default, and the pinned workspace sizes" {
    // C:bzlib.c:176-214 — levels 1..9, default 9, the fixed level-9
    // envelope.
    try testing.expectEqual(@as(usize, 1), @sizeOf(Level));
    try testing.expectEqual(Level.@"9", @as(Options, .{}).level);
    var number: u8 = 1;
    while (number <= 9) : (number += 1) {
        const level = Level.fromInt(number) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(number, @backingInt(level));
    }
    try testing.expectEqual(@as(?Level, null), Level.fromInt(0));
    try testing.expectEqual(@as(?Level, null), Level.fromInt(10));
    try testing.expectEqual(@as(usize, 7_518_052), @sizeOf(Buffer));
    try testing.expectEqual(@as(usize, 51_532), @sizeOf(State));
    try testing.expectEqual(@as(usize, 4096), @sizeOf(@FieldType(Buffer, "staging")));
    try testing.expectEqual(@as(usize, 140), @sizeOf(@FieldType(Buffer, "reserve")));
}

test "encode: maxCompressedLength is the pinned provable bound" {
    // The note §5.1 formula: 14 for empty input, 6,519 for a one-byte input.
    try testing.expectEqual(@as(usize, 14), maxCompressedLength(0));
    try testing.expectEqual(@as(usize, 6519), maxCompressedLength(1));
    // The bound covers every pinned level-9 shape and the worst-case RLE1
    // 4-run shape at every level.
    const a4 = repeat.repeatString("a", 4);
    try testing.expect(maxCompressedLength(a4.len) >= 39);
    const ab = try testing.allocator.alloc(u8, 120_000);
    defer testing.allocator.free(ab);
    for (ab, 0..) |*byte, i| byte.* = if ((i & 1) == 0) 'a' else 'b';
    var target: [4096]u8 = undefined;
    const n = try compressBuffered(ab, &target, &test_buffer, .{ .level = .@"1" });
    try testing.expect(n <= maxCompressedLength(ab.len));
    const run = try testing.allocator.alloc(u8, 50_000);
    defer testing.allocator.free(run);
    fastmem.set(u8, run, 0x61);
    const target_run = try testing.allocator.alloc(u8, maxCompressedLength(run.len));
    defer testing.allocator.free(target_run);
    const n_run = try compressBuffered(run, target_run, &test_buffer, .{ .level = .@"9" });
    try testing.expect(n_run <= target_run.len);
}

test "encode: every level writes its 14-byte empty stream" {
    // T §2.2.4, T5 — BZh<level> + end marker + combined CRC 0; the note
    // verified the CLI/Python bytes at all nine levels.
    var target: [14 + 32]u8 = undefined;
    for (golden.empty_streams, 0..) |want, i| {
        sentinel.fill(&target);
        const level: Level = @fromBackingInt(@as(u8, @intCast(i + 1)));
        const n = try compressBuffered("", &target, &test_buffer, .{ .level = level });
        try testing.expectEqual(@as(usize, 14), n);
        try testing.expectEqualSlices(u8, &want, target[0..n]);
        try sentinel.expect(&target, n);
    }
}

test "encode: the published reference streams match byte for byte" {
    // libbzip2 1.0.8 output from the existing fixtures:
    //   golden.go_hello_world   = bz2.compress("hello world\n", 9)
    //   golden.hello_world      = bz2.compress("Hello, world!", 9)
    //   golden.two_block_level1 = bz2.compress("abcdefghij"*12000, 1)
    try expectEncode(.@"9", "hello world\n", &golden.go_hello_world);
    try expectEncode(.@"9", "Hello, world!", &golden.hello_world);
    const multi = repeat.repeatString("abcdefghij", 12_000);
    try expectEncode(.@"1", multi, &golden.two_block_level1);
}

test "encode: RLE1 run boundaries and periodic tie-order pins" {
    // T §2.2.1.1, C:bzlib.c:236-284, C:blocksort.c — libbzip2 1.0.8 streams.
    // a*4 (count 0), a*255 (count 251), a*256 (split 255+1), a*259 (count
    // 255 on decode; encoder caps at 255 and splits).
    const a4 = hex(
        "425a6831314159265359881233a600000241004000200020002100820b" ++
            "177245385090881233a6",
    );
    try expectEncode(.@"1", "aaaa", &a4);
    const a259 = hex(
        "425a68313141592653594bad946c000002c100c00020000008200020aa6d" ++
            "4198c5478bb9229c284825d6ca3600",
    );
    try expectEncode(.@"1", repeat.repeatString("a", 259), &a259);
    const a255 = hex(
        "425a68393141592653598685b5180000000100a00000082000210082831" ++
            "772453850908685b518",
    );
    try expectEncode(.@"9", repeat.repeatString("a", 255), &a255);
    const a256 = hex(
        "425a6839314159265359efac2e370000008100a00000082000210082931" ++
            "77245385090efac2e37",
    );
    try expectEncode(.@"9", repeat.repeatString("a", 256), &a256);

    // "abba" * 2501 (nblock 10004, mainSort): libbzip2's origPtr is 3407,
    // not the equal-rotation class end 5001 (T9).
    const abba = hex(
        "425a683131415926535982ddad780006a781003000200020a4083485469" ++
            "0a8d2151a42a38bb9229c2848416ed6bc00",
    );
    try expectEncode(.@"1", repeat.repeatString("abba", 2501), &abba);

    // "ab" * 60000 at levels 1 and 9: level 1 splits into two blocks with a
    // pending-run boundary; level 9 is one block.
    const ab_plain = try testing.allocator.alloc(u8, 120_000);
    defer testing.allocator.free(ab_plain);
    for (ab_plain, 0..) |*byte, i| byte.* = if ((i & 1) == 0) 'a' else 'b';
    const ab_level1 = hex(
        "425a6831314159265359f14b8b270061a3010030002000308029194250" ++
            "5aa1282e6282b24ca6b35b83225400271902006000400041481064a15" ++
            "1a285471772453850904f568765",
    );
    try expectEncode(.@"1", ab_plain, &ab_level1);
    const ab_level9 = hex(
        "425a6839314159265359b24c687e00752f8100300020003080291814495" ++
            "814495c5dc914e14242c931a1f8",
    );
    try expectEncode(.@"9", ab_plain, &ab_level9);
}

test "encode: the libbzip2 samples recompress to their reference streams" {
    // The three libbzip2 sample streams (levels 1, 2, 3; C:Makefile:56-70);
    // sample3's decoded bytes are the committed .ref fixture.
    try expectEncode(.@"3", fixtures.sample3_ref, fixtures.sample3_bz2);

    const plain1 = try testing.allocator.alloc(u8, 98_696);
    defer testing.allocator.free(plain1);
    const n1 = try decode.decompress(fixtures.sample1_bz2, plain1);
    try testing.expectEqual(@as(usize, 98_696), n1);
    try expectEncode(.@"1", plain1, fixtures.sample1_bz2);

    const plain2 = try testing.allocator.alloc(u8, 212_340);
    defer testing.allocator.free(plain2);
    const n2 = try decode.decompress(fixtures.sample2_bz2, plain2);
    try testing.expectEqual(@as(usize, 212_340), n2);
    try expectEncode(.@"2", plain2, fixtures.sample2_bz2);
}

test "encode: target too small is BufferTooSmall before writing past it" {
    // The encode cap: one byte short fails; the stream bytes are not
    // published past the cap.
    const want: []const u8 = &golden.go_hello_world;
    var short: [want.len - 1]u8 = undefined;
    sentinel.fill(&short);
    try testing.expectError(
        error.BufferTooSmall,
        compressBuffered("hello world\n", &short, &test_buffer, .{}),
    );
    try sentinel.expect(&short, 0);

    const exact = try testing.allocator.alloc(u8, want.len + 16);
    defer testing.allocator.free(exact);
    sentinel.fill(exact);
    const n = try compressBuffered("hello world\n", exact, &test_buffer, .{});
    try testing.expectEqual(want.len, n);
    try testing.expectEqualSlices(u8, want, exact[0..n]);
    try sentinel.expect(exact, n);

    // The stack convenience form (`compress`) produces the same stream.
    var stack_target: [64]u8 = undefined;
    sentinel.fill(&stack_target);
    const sn = try compress("hello world\n", &stack_target, .{});
    try testing.expectEqual(want.len, sn);
    try testing.expectEqualSlices(u8, want, stack_target[0..sn]);
    try sentinel.expect(&stack_target, sn);
}
