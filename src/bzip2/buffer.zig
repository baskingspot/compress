//! The decoder's caller-owned workspace, `decode.Buffer` (3,637,440 bytes),
//! and the per-block scalar state it carries between streaming fills.
//!
//! The layout is the one `docs/slop/research/bzip2-notes.md` §5.2 pins: the
//! reference's level-9 `DState + tt` is 3,664,144 bytes (`C:decompress.c:
//! 211-220`); this workspace is smaller because `perm` holds `u16` symbol
//! indices rather than `i32`s and the scalar save area is fixed at 64 bytes.
//! Field order is chosen for zero padding; the comptime asserts pin both the
//! scalar state and the whole struct to the README's figures.
//!
//! Nothing here is initialized by the codec at `init` time: the one-shot
//! decode and the streaming reader write every field they read.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const common = @import("common.zig");

/// Per-block scalars that outlive one call: the streaming reader expands
/// RLE1 lazily across fills, so the inverse-BWT walk, the RLE1 run state, the
/// randomization schedule, and the block checksum state live here. Sixteen
/// `u32`s = 64 bytes, the note's scalar-state row.
pub const State = struct {
    /// `C:decompress.c:253-264` — the 24-bit origin pointer.
    orig_ptr: u32,
    /// `C:decompress.c:358` — the decoded symbol count after EOB.
    nblock: u32,
    /// `100000 * level`, the block symbol capacity.
    nblock_max: u32,
    /// `C:decompress.c:565-580` — the next link in the inverse-BWT walk.
    t_pos: u32,
    /// BWT symbols consumed by the RLE1 walk, 0..nblock.
    nblock_used: u32,
    /// The running CRC-32/BZIP2 register of the block's emitted bytes.
    block_crc: u32,
    /// The block header's stored BlockCRC.
    stored_block_crc: u32,
    /// The stream's running combined CRC (`C:bzlib.c:832-835`).
    combined_crc: u32,
    /// `C:decompress.c:283-284` — used-byte count and `nInUse + 2`.
    n_in_use: u32,
    alpha_size: u32,
    /// `C:decompress.c:287-290` — the tree count and clamped selector count.
    n_groups: u32,
    n_selectors: u32,
    /// `C:bzlib_private.h:129-149` — `rNToGo` and `rTPos`.
    rand_n_to_go: u32,
    rand_pos: u32,
    /// Packed RLE1 state: bits 0..7 `repeat_left`, bits 8..15
    /// `repeat_byte`, bits 16..23 `run_len`, bit 24 `expect_count`, bit 25
    /// `randomized`.
    rle: u32,
    /// `blockSize100k`, 1..9.
    level: u32,

    pub const repeat_left_shift = 0;
    pub const repeat_byte_shift = 8;
    pub const run_len_shift = 16;
    pub const expect_count_bit: u32 = 1 << 24;
    pub const randomized_bit: u32 = 1 << 25;

    pub fn repeatLeft(self: State) u8 {
        return @truncate(self.rle >> repeat_left_shift);
    }

    pub fn repeatByte(self: State) u8 {
        return @truncate(self.rle >> repeat_byte_shift);
    }

    pub fn runLen(self: State) u8 {
        return @truncate(self.rle >> run_len_shift);
    }

    pub fn expectCount(self: State) bool {
        return (self.rle & expect_count_bit) != 0;
    }

    pub fn randomized(self: State) bool {
        return (self.rle & randomized_bit) != 0;
    }

    /// Write every RLE1 field at once: the flags share the word.
    pub fn setRle(
        self: *State,
        repeat_left: u8,
        repeat_byte: u8,
        run_len: u8,
        expect_count: bool,
        is_randomized: bool,
    ) void {
        assert(run_len <= 4);
        self.rle = (@as(u32, repeat_left) << repeat_left_shift) |
            (@as(u32, repeat_byte) << repeat_byte_shift) |
            (@as(u32, run_len) << run_len_shift) |
            (if (expect_count) expect_count_bit else 0) |
            (if (is_randomized) randomized_bit else 0);
    }

    pub fn setRepeatLeft(self: *State, repeat_left: u8) void {
        const mask: u32 = @as(u32, 0xFF) << repeat_left_shift;
        self.rle = (self.rle & ~mask) | (@as(u32, repeat_left) << repeat_left_shift);
    }

    pub fn setRunLen(self: *State, run_len: u8) void {
        assert(run_len <= 4);
        const mask: u32 = @as(u32, 0xFF) << run_len_shift;
        self.rle = (self.rle & ~mask) | (@as(u32, run_len) << run_len_shift);
    }

    pub fn setExpectCount(self: *State, expect_count: bool) void {
        if (expect_count) {
            self.rle |= expect_count_bit;
        } else {
            self.rle &= ~expect_count_bit;
        }
    }
};

/// The decoder workspace. See the file header for the layout contract.
pub const Buffer = struct {
    /// Symbol-map bitmap scratch (`C:decompress.c:266-284`), one bit per
    /// byte value. Placed first so the four `u64`s need no padding.
    in_use: [4]u64,
    /// `C:decompress.c:500-522,565-580` — the inverse-BWT link/byte table:
    /// low 8 bits are the last-column byte, high 24 bits the next index.
    tt: [common.max_block_size]u32,
    /// `C:decompress.c:500-522` — per-byte counts of the block's symbols.
    unzftab: [256]u32,
    /// `C:decompress.c:500-522` — cumulative counts, 257 entries.
    cftab: [257]u32,
    /// `C:huffman.c:170-200` — per-tree decode limits (first 23 entries
    /// used, as in the reference).
    limit: [common.n_groups][common.max_alpha_size]i32,
    /// `C:huffman.c:170-200` — per-tree decode bases.
    base: [common.n_groups][common.max_alpha_size]i32,
    /// `C:huffman.c:170-200` — per-tree canonical symbol order.
    perm: [common.n_groups][common.max_alpha_size]u16,
    /// `C:decompress.c:322-335` — per-tree code lengths.
    len: [common.n_groups][common.max_alpha_size]u8,
    /// `C:decompress.c:291-320` — the inverse-MTF-decoded selector list.
    /// The streaming reader also serves decoded output through this region
    /// once a block's entropy layers have finished with it.
    selectors: [common.max_selectors]u8,
    /// `C:decompress.c:364-376` — used bytes ascending, then the live MTF
    /// list over the block's symbols.
    mtf: [256]u8,
    /// `C:decompress.c:337-353` — per-tree minimum code length.
    min_lens: [common.n_groups]u8,
    /// The per-block scalars that outlive one fill.
    state: State,
};

comptime {
    assert(@sizeOf(State) == 64);
    assert(@sizeOf(Buffer) == 3_637_440);
}

test "buffer: the pinned sizes are the README's figures" {
    // The note's §5.2 table: 3,600,000 + 1,024 + 1,028 + 6,192 + 6,192 +
    // 3,096 + 1,548 + 18,002 + 256 + 32 + 6 + 64 = 3,637,440.
    try testing.expectEqual(@as(usize, 64), @sizeOf(State));
    try testing.expectEqual(@as(usize, 3_637_440), @sizeOf(Buffer));
    try testing.expectEqual(@as(usize, 18_002), @sizeOf(@FieldType(Buffer, "selectors")));
}
