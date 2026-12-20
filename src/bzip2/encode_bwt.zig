//! The bzip2 encoder's block transforms: RLE1 input encoding, the cyclic
//! Burrows-Wheeler sort, and MTF/RLE2 symbol generation.
//!
//! The algorithms are ports of libbzip2 1.0.8 (`C:bzlib.c:216-329` for RLE1,
//! `C:blocksort.c` for the two sorts, `C:compress.c:120-231` for MTF/RLE2).
//! Byte parity with the reference requires the exact tie behavior: both the
//! `fallbackSort` path (small blocks and repetitive ones after the work
//! budget runs out) and the `mainSort` path (with `mainQSort3`,
//! `mainSimpleSort`, and the substring compare `mainGtU`) place equal
//! rotations differently, and `origPtr` records rotation 0's row. They are
//! ported verbatim in structure. The BWT last-column bytes are invariant
//! under tie order (identical rotations have identical preceding bytes).
//!
//! The functions take caller-owned slices: a block's RLE1 bytes and its
//! overshoot tail, the sorted-order `ptr` array, the `quadrant`/`eclass`
//! workspace, and the 2-byte frequency table `ftab`. Nothing is allocated.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const repeat = @import("../repeat.zig");
const common = @import("common.zig");
const crc32 = @import("crc32.zig");

/// `C:bzlib_private.h:189-193` — the comparison overshoot:
/// `BZ_N_RADIX + BZ_N_QSORT + BZ_N_SHELL + 2`.
pub const overshoot: usize = 2 + 12 + 18 + 2;
/// `C:blocksort.c:1044-1045` — blocks below this many symbols use
/// `fallbackSort`; the rest start with `mainSort`.
pub const main_sort_threshold: u32 = 10_000;
/// `C:blocksort.c:1056-1064` — the CLI's default work factor (30), clamped to
/// 1..100.
pub const default_work_factor: u32 = 30;
/// `C:blocksort.c:536-543` — quicksort thresholds and stack depth.
const main_qsort_small_thresh: i32 = 20;
const main_qsort_depth_thresh: i32 = 14;
const main_qsort_stack_size: usize = 100;
const fallback_qsort_small_thresh: i32 = 10;
const fallback_qsort_stack_size: usize = 100;
/// `C:blocksort.c:606-611` — Knuth's shell-sort increments.
const shell_incs = [_]u32{
    1,    4,    13,    40,    121,    364,    1093,
    3280, 9841, 29524, 88573, 265720, 797161, 2391484,
};
/// `C:blocksort.c:690-691` — the big-bucket `ftab` flag bit and its clear
/// mask.
const set_mask: u32 = 1 << 21;
const clear_mask: u32 = ~set_mask;

// ---------------------------------------------------------------------------
// RLE1
// ---------------------------------------------------------------------------

/// The RLE1 encode state (`C:bzlib.c:216-329`): the pending run character and
/// length. `ch == 256` (the reference's `state_in_ch` init) means no run is
/// pending; `len` is capped at 255 so a run emits a count byte of at most 251
/// (`C:bzlib.c:260-284`).
pub const Rle1 = struct {
    /// The pending run's byte value, or 256 when empty.
    ch: u32,
    /// The pending run's length, 0..255.
    len: u32,

    /// The reference's `init_RL`: no pending run (`C:bzlib.c:181-186`).
    pub fn init() Rle1 {
        return .{ .ch = 256, .len = 0 };
    }

    /// `C:bzlib.c:189-194` — true when no pending pair would be flushed.
    pub fn isEmpty(self: *const Rle1) bool {
        return !(self.ch < 256 and self.len > 0);
    }

    /// `C:bzlib.c:216-284` — commit the pending pair into the block buffer,
    /// updating the raw block CRC over the original bytes and the used-symbol
    /// map (`in_use`, whose count byte is a block symbol for runs of 4+).
    pub fn flushPending(
        self: *Rle1,
        block: []u8,
        nblock: *u32,
        crc: *u32,
        in_use: *[256]bool,
    ) void {
        if (self.ch < 256) self.addPair(block, nblock, crc, in_use);
        self.ch = 256;
        self.len = 0;
    }

    /// `C:bzlib.c:288-329` (`ADD_CHAR_TO_BLOCK`) — feed one original byte.
    /// The fast path commits a length-1 run immediately; the general path
    /// accumulates up to 255 and commits a longer run through `addPair`.
    pub fn feed(
        self: *Rle1,
        byte: u8,
        block: []u8,
        nblock: *u32,
        crc: *u32,
        in_use: *[256]bool,
    ) void {
        const ch: u32 = byte;
        if (ch != self.ch and self.len == 1) {
            const prev: u8 = @truncate(self.ch);
            crc.* = crc32.updateByte(crc.*, prev);
            in_use[prev] = true;
            const at: usize = @intCast(nblock.*);
            assert(at < block.len);
            block[at] = prev;
            nblock.* += 1;
            self.ch = ch;
        } else if (ch != self.ch or self.len == 255) {
            if (self.ch < 256) self.addPair(block, nblock, crc, in_use);
            self.ch = ch;
            self.len = 1;
        } else {
            self.len += 1;
        }
    }

    /// `C:bzlib.c:236-284` (`add_pair_to_block`).
    fn addPair(
        self: *Rle1,
        block: []u8,
        nblock: *u32,
        crc: *u32,
        in_use: *[256]bool,
    ) void {
        assert(self.ch < 256);
        assert(self.len >= 1);
        assert(self.len <= 255);
        const byte: u8 = @truncate(self.ch);
        var i: u32 = 0;
        while (i < self.len) : (i += 1) crc.* = crc32.updateByte(crc.*, byte);
        in_use[byte] = true;
        const at: usize = @intCast(nblock.*);
        if (self.len <= 3) {
            const out_len: usize = @intCast(self.len);
            assert(at + out_len <= block.len);
            var k: usize = 0;
            while (k < out_len) : (k += 1) block[at + k] = byte;
            nblock.* += self.len;
        } else {
            assert(at + 5 <= block.len);
            const count: u8 = @intCast(self.len - 4);
            in_use[count] = true;
            block[at] = byte;
            block[at + 1] = byte;
            block[at + 2] = byte;
            block[at + 3] = byte;
            block[at + 4] = count;
            nblock.* += 5;
        }
    }
};

// ---------------------------------------------------------------------------
// MTF / RLE2
// ---------------------------------------------------------------------------

/// What `generateMtfValues` produced: the MTF symbol count (including EOB)
/// and the used-byte count.
pub const MtfResult = struct {
    n_mtf: u32,
    n_in_use: u32,
};

/// `C:compress.c:120-231` (`makeMaps_e` + `generateMTFValues`) — map the
/// block's used bytes to ascending ranks, run MTF over `ptr`'s sorted order,
/// and write the RUNA/RUNB and MTF-index symbol stream into `mtfv` with its
/// frequencies in `mtf_freq`. The end-of-block symbol is `n_in_use + 1` and
/// closes the stream.
///
/// `ptr[0..nblock]` is the sorted order, `block[0..nblock]` the RLE1 bytes.
/// `unseq_to_seq` receives each used byte's rank; `mtfv` must hold
/// `nblock + 1` symbols.
pub fn generateMtfValues(
    ptr: []const u32,
    block: []const u8,
    in_use: *const [256]bool,
    unseq_to_seq: *[256]u8,
    mtfv: []u16,
    mtf_freq: *[common.max_alpha_size]i32,
) MtfResult {
    const nblock = ptr.len;
    assert(nblock >= 1);
    assert(block.len >= nblock);
    assert(mtfv.len >= nblock + 1);

    var n_in_use: u32 = 0;
    for (0..256) |i| {
        if (in_use[i]) {
            unseq_to_seq[i] = @intCast(n_in_use);
            n_in_use += 1;
        }
    }
    assert(n_in_use >= 1);
    assert(n_in_use <= 256);
    const eob: u32 = n_in_use + 1;
    for (0..@as(usize, @intCast(eob)) + 1) |i| mtf_freq[i] = 0;

    var yy: [256]u8 = undefined;
    for (0..n_in_use) |i| yy[i] = @intCast(i);

    var wr: usize = 0;
    var z_pend: u32 = 0;
    for (0..nblock) |i| {
        assert(wr <= i);
        var j: i32 = @as(i32, @intCast(ptr[i])) - 1;
        if (j < 0) j += @intCast(nblock);
        const ll_i = unseq_to_seq[block[@intCast(j)]];
        if (yy[0] == ll_i) {
            z_pend += 1;
        } else {
            if (z_pend > 0) {
                z_pend -= 1;
                while (true) {
                    if ((z_pend & 1) != 0) {
                        mtfv[wr] = common.runb;
                        wr += 1;
                        mtf_freq[common.runb] += 1;
                    } else {
                        mtfv[wr] = common.runa;
                        wr += 1;
                        mtf_freq[common.runa] += 1;
                    }
                    if (z_pend < 2) break;
                    z_pend = (z_pend - 2) / 2;
                }
                z_pend = 0;
            }
            // C:compress.c:194-206 — move ll_i to the front, shifting the
            // intervening entries one slot back (index ryy_j is the distance).
            var rtmp = yy[1];
            yy[1] = yy[0];
            var ryy_j: usize = 1;
            while (ll_i != rtmp) {
                ryy_j += 1;
                assert(ryy_j < n_in_use);
                const rtmp2 = rtmp;
                rtmp = yy[ryy_j];
                yy[ryy_j] = rtmp2;
            }
            yy[0] = rtmp;
            mtfv[wr] = @intCast(ryy_j + 1);
            wr += 1;
            mtf_freq[ryy_j + 1] += 1;
        }
    }

    if (z_pend > 0) {
        z_pend -= 1;
        while (true) {
            if ((z_pend & 1) != 0) {
                mtfv[wr] = common.runb;
                wr += 1;
                mtf_freq[common.runb] += 1;
            } else {
                mtfv[wr] = common.runa;
                wr += 1;
                mtf_freq[common.runa] += 1;
            }
            if (z_pend < 2) break;
            z_pend = (z_pend - 2) / 2;
        }
    }

    mtfv[wr] = @intCast(eob);
    wr += 1;
    mtf_freq[@intCast(eob)] += 1;
    assert(wr <= nblock + 1);
    return .{ .n_mtf = @intCast(wr), .n_in_use = n_in_use };
}

// ---------------------------------------------------------------------------
// BWT sort
// ---------------------------------------------------------------------------

/// `C:blocksort.c:1031-1089` (`BZ2_blockSort`) — sort the cyclic rotations of
/// `block[0..nblock]` into `ptr[0..nblock]` and return the row where rotation
/// 0 landed (`origPtr`).
///
/// `block` holds the nblock bytes followed by `overshoot` bytes of room for
/// the comparison tail. `eclass` is the fallback sort's `u32` view over the
/// same memory as `block` (length at least `nblock`); `quadrant` is the main
/// sort's `u16` array (length at least `nblock + overshoot`); `ftab` holds
/// 65,537 entries.
///
/// `nblock < 10000` uses `fallbackSort`; larger blocks run `mainSort` with
/// the `work_factor` budget (`nblock * ((work_factor - 1) / 3)`, clamped
/// 1..100) and fall back to `fallbackSort` when the budget runs out
/// (`C:blocksort.c:1044-1080`).
pub fn blockSort(
    ptr: []u32,
    block: []u8,
    eclass: []u32,
    quadrant: []u16,
    ftab: []u32,
    nblock: u32,
    work_factor: u32,
) u32 {
    assert(nblock >= 1);
    const n: usize = nblock;
    assert(ptr.len >= n);
    assert(block.len >= n + overshoot);
    assert(eclass.len >= n);
    assert(quadrant.len >= n + overshoot);
    assert(ftab.len >= 65537);
    assert(@intFromPtr(eclass.ptr) == @intFromPtr(block.ptr));

    if (nblock < main_sort_threshold) {
        fallbackSort(ptr, block, eclass, ftab, nblock);
    } else {
        var wfact = work_factor;
        if (wfact < 1) wfact = 1;
        if (wfact > 100) wfact = 100;
        var budget: i64 = @as(i64, nblock) * @as(i64, (wfact - 1) / 3);
        mainSort(ptr, block, quadrant, ftab, nblock, &budget);
        if (budget < 0) fallbackSort(ptr, block, eclass, ftab, nblock);
    }

    var orig: u32 = 0;
    var found = false;
    for (0..n) |i| {
        if (ptr[i] == 0) {
            orig = @intCast(i);
            found = true;
            break;
        }
    }
    assert(found);
    return orig;
}

// ---------------------------------------------------------------------------
// fallbackSort (`C:blocksort.c:212-329`)
// ---------------------------------------------------------------------------

fn fallbackSetBit(bhtab: []u32, zz: i32) void {
    assert(zz >= 0);
    const zi: usize = @intCast(zz);
    bhtab[zi >> 5] |= @as(u32, 1) << @intCast(zi & 31);
}

fn fallbackClearBit(bhtab: []u32, zz: i32) void {
    assert(zz >= 0);
    const zi: usize = @intCast(zz);
    bhtab[zi >> 5] &= ~(@as(u32, 1) << @intCast(zi & 31));
}

fn fallbackIsSet(bhtab: []const u32, zz: i32) bool {
    assert(zz >= 0);
    const zi: usize = @intCast(zz);
    return (bhtab[zi >> 5] & (@as(u32, 1) << @intCast(zi & 31))) != 0;
}

fn fallbackWord(bhtab: []const u32, zz: i32) u32 {
    assert(zz >= 0);
    return bhtab[@as(usize, @intCast(zz)) >> 5];
}

fn fallbackUnaligned(zz: i32) bool {
    assert(zz >= 0);
    return (@as(u32, @intCast(zz)) & 0x1f) != 0;
}

/// `C:blocksort.c:212-329` — the O(N log^2 N) fallback sort. `eclass` is the
/// `u32` view over `block`'s memory; the block's bytes are restored into
/// `block[0..nblock]` before returning.
fn fallbackSort(
    fmap: []u32,
    block: []u8,
    eclass: []u32,
    bhtab: []u32,
    nblock: u32,
) void {
    const n: i32 = @intCast(nblock);
    var ftab: [257]i32 = undefined;
    var ftab_copy: [256]i32 = undefined;

    // C:blocksort.c:232-244 — initial 1-byte radix sort; equal first bytes
    // are placed in ascending order? The reference fills from the end
    // downward, so earlier positions land in later slots; the refinement
    // below fixes the final order.
    for (0..257) |i| ftab[i] = 0;
    for (0..@as(usize, @intCast(n))) |i| ftab[block[i]] += 1;
    for (0..256) |i| ftab_copy[i] = ftab[i];
    for (1..257) |i| ftab[i] += ftab[i - 1];
    for (0..@as(usize, @intCast(n))) |i| {
        const j = block[i];
        const k = ftab[j] - 1;
        ftab[j] = k;
        fmap[@intCast(k)] = @intCast(i);
    }

    // C:blocksort.c:246-252 — the bucket-header bitmap and sentinel bits.
    const n_bhtab: usize = 2 + @as(usize, @intCast(nblock)) / 32;
    for (0..n_bhtab) |i| bhtab[i] = 0;
    for (0..256) |i| fallbackSetBit(bhtab, ftab[i]);
    for (0..32) |i| {
        fallbackSetBit(bhtab, n + 2 * @as(i32, @intCast(i)));
        fallbackClearBit(bhtab, n + 2 * @as(i32, @intCast(i)) + 1);
    }

    var h: i32 = 1;
    while (true) {
        var j: i32 = 0;
        var ii: i32 = 0;
        while (ii < n) : (ii += 1) {
            if (fallbackIsSet(bhtab, ii)) j = ii;
            var k: i32 = @as(i32, @intCast(fmap[@intCast(ii)])) - h;
            if (k < 0) k += n;
            eclass[@intCast(k)] = @intCast(j);
        }

        var n_not_done: i32 = 0;
        var r: i32 = -1;
        while (true) {
            var k: i32 = r + 1;
            while (fallbackIsSet(bhtab, k) and fallbackUnaligned(k)) k += 1;
            if (fallbackIsSet(bhtab, k)) {
                while (fallbackWord(bhtab, k) == 0xFFFF_FFFF) k += 32;
                while (fallbackIsSet(bhtab, k)) k += 1;
            }
            const l: i32 = k - 1;
            if (l >= n) break;
            while (!fallbackIsSet(bhtab, k) and fallbackUnaligned(k)) k += 1;
            if (!fallbackIsSet(bhtab, k)) {
                while (fallbackWord(bhtab, k) == 0x0000_0000) k += 32;
                while (!fallbackIsSet(bhtab, k)) k += 1;
            }
            r = k - 1;
            if (r >= n) break;

            if (r > l) {
                n_not_done += r - l + 1;
                fallbackQSort3(fmap, eclass, l, r);
                var cc: i32 = -1;
                var idx2: i32 = l;
                while (idx2 <= r) : (idx2 += 1) {
                    const cc1: i32 = @intCast(eclass[@intCast(fmap[@intCast(idx2)])]);
                    if (cc != cc1) {
                        fallbackSetBit(bhtab, idx2);
                        cc = cc1;
                    }
                }
            }
        }

        h *= 2;
        if (h > n or n_not_done == 0) break;
    }

    // C:blocksort.c:313-322 — reconstruct the block bytes from the bucket
    // counts stored in ftab_copy.
    var j: i32 = 0;
    var i: usize = 0;
    while (i < @as(usize, @intCast(n))) : (i += 1) {
        while (ftab_copy[@intCast(j)] == 0) j += 1;
        ftab_copy[@intCast(j)] -= 1;
        block[@intCast(fmap[i])] = @intCast(j);
    }
    assert(j < 256);
}

/// `C:blocksort.c:45-77` (`fallbackSimpleSort`) — insertion sort over the
/// `eclass` keys, with the reference's 4-gap pre-pass.
fn fallbackSimpleSort(fmap: []u32, eclass: []const u32, lo: i32, hi: i32) void {
    if (lo == hi) return;
    if (hi - lo > 3) {
        var i: i32 = hi - 4;
        while (i >= lo) : (i -= 1) {
            const tmp = fmap[@intCast(i)];
            const ec_tmp = eclass[@intCast(tmp)];
            var j: i32 = i + 4;
            while (j <= hi and ec_tmp > eclass[@intCast(fmap[@intCast(j)])]) : (j += 4) {
                fmap[@intCast(j - 4)] = fmap[@intCast(j)];
            }
            fmap[@intCast(j - 4)] = tmp;
        }
    }
    var i: i32 = hi - 1;
    while (i >= lo) : (i -= 1) {
        const tmp = fmap[@intCast(i)];
        const ec_tmp = eclass[@intCast(tmp)];
        var j: i32 = i + 1;
        while (j <= hi and ec_tmp > eclass[@intCast(fmap[@intCast(j)])]) : (j += 1) {
            fmap[@intCast(j - 1)] = fmap[@intCast(j)];
        }
        fmap[@intCast(j - 1)] = tmp;
    }
}

fn fswap(fmap: []u32, p1: i32, p2: i32) void {
    const tmp = fmap[@intCast(p1)];
    fmap[@intCast(p1)] = fmap[@intCast(p2)];
    fmap[@intCast(p2)] = tmp;
}

/// `C:blocksort.c:83-93` (`fvswap`) — swap `count` consecutive entries.
fn fvswap(fmap: []u32, p1_in: i32, p2_in: i32, count_in: i32) void {
    var p1 = p1_in;
    var p2 = p2_in;
    var count = count_in;
    while (count > 0) {
        fswap(fmap, p1, p2);
        p1 += 1;
        p2 += 1;
        count -= 1;
    }
}

/// `C:blocksort.c:105-210` (`fallbackQSort3`) — 3-way quicksort with the
/// reference's deterministic pseudo-random pivot and stack discipline.
fn fallbackQSort3(fmap: []u32, eclass: []const u32, lo_st: i32, hi_st: i32) void {
    var stack_lo: [fallback_qsort_stack_size]i32 = undefined;
    var stack_hi: [fallback_qsort_stack_size]i32 = undefined;
    var sp: usize = 0;
    var r: u32 = 0;

    stack_lo[sp] = lo_st;
    stack_hi[sp] = hi_st;
    sp += 1;

    while (sp > 0) {
        assert(sp < fallback_qsort_stack_size - 1);
        sp -= 1;
        const lo = stack_lo[sp];
        const hi = stack_hi[sp];
        if (hi - lo < fallback_qsort_small_thresh) {
            fallbackSimpleSort(fmap, eclass, lo, hi);
            continue;
        }

        // C:blocksort.c:147-152 — the pivot choice: Sedgewick's constants.
        r = ((r * 7621) + 1) % 32768;
        const r3 = r % 3;
        var med: u32 = undefined;
        if (r3 == 0) {
            med = eclass[@intCast(fmap[@intCast(lo)])];
        } else if (r3 == 1) {
            med = eclass[@intCast(fmap[@intCast((lo + hi) >> 1)])];
        } else {
            med = eclass[@intCast(fmap[@intCast(hi)])];
        }

        var un_lo: i32 = lo;
        var lt_lo: i32 = lo;
        var un_hi: i32 = hi;
        var gt_hi: i32 = hi;

        while (true) {
            while (true) {
                if (un_lo > un_hi) break;
                const diff: i32 = @as(i32, @intCast(eclass[@intCast(fmap[@intCast(un_lo)])])) -
                    @as(i32, @intCast(med));
                if (diff == 0) {
                    fswap(fmap, un_lo, lt_lo);
                    lt_lo += 1;
                    un_lo += 1;
                    continue;
                }
                if (diff > 0) break;
                un_lo += 1;
            }
            while (true) {
                if (un_lo > un_hi) break;
                const diff: i32 = @as(i32, @intCast(eclass[@intCast(fmap[@intCast(un_hi)])])) -
                    @as(i32, @intCast(med));
                if (diff == 0) {
                    fswap(fmap, un_hi, gt_hi);
                    gt_hi -= 1;
                    un_hi -= 1;
                    continue;
                }
                if (diff < 0) break;
                un_hi -= 1;
            }
            if (un_lo > un_hi) break;
            fswap(fmap, un_lo, un_hi);
            un_lo += 1;
            un_hi -= 1;
        }

        if (gt_hi < lt_lo) continue;

        var nn: i32 = @min(lt_lo - lo, un_lo - lt_lo);
        fvswap(fmap, lo, un_lo - nn, nn);
        var mm: i32 = @min(hi - gt_hi, gt_hi - un_hi);
        fvswap(fmap, un_lo, hi - mm + 1, mm);

        nn = lo + un_lo - lt_lo - 1;
        mm = hi - (gt_hi - un_hi) + 1;

        if (nn - lo > hi - mm) {
            stack_lo[sp] = lo;
            stack_hi[sp] = nn;
            sp += 1;
            stack_lo[sp] = mm;
            stack_hi[sp] = hi;
            sp += 1;
        } else {
            stack_lo[sp] = mm;
            stack_hi[sp] = hi;
            sp += 1;
            stack_lo[sp] = lo;
            stack_hi[sp] = nn;
            sp += 1;
        }
    }
}

// ---------------------------------------------------------------------------
// mainSort (`C:blocksort.c:390-1031`)
// ---------------------------------------------------------------------------

fn mainGtU(
    pos1_in: u32,
    pos2_in: u32,
    block: []const u8,
    quadrant: []const u16,
    nblock: u32,
    budget: *i64,
) bool {
    assert(pos1_in != pos2_in);
    var pos1 = pos1_in;
    var pos2 = pos2_in;

    // C:blocksort.c:395-424 — the first 12 bytes compare without quadrant or
    // budget.
    var k_byte: usize = 0;
    while (k_byte < 12) : (k_byte += 1) {
        const c1 = block[pos1];
        const c2 = block[pos2];
        if (c1 != c2) return c1 > c2;
        pos1 += 1;
        pos2 += 1;
    }

    var k: i64 = @as(i64, nblock) + 8;
    while (true) {
        // C:blocksort.c:428-488 — 8 (byte, quadrant) comparisons, then the
        // wrap and the budget decrement.
        var round: usize = 0;
        while (round < 8) : (round += 1) {
            const c1 = block[pos1];
            const c2 = block[pos2];
            if (c1 != c2) return c1 > c2;
            const s1 = quadrant[pos1];
            const s2 = quadrant[pos2];
            if (s1 != s2) return s1 > s2;
            pos1 += 1;
            pos2 += 1;
        }
        if (pos1 >= nblock) pos1 -= nblock;
        if (pos2 >= nblock) pos2 -= nblock;
        k -= 8;
        budget.* -= 1;
        if (k < 0) break;
    }
    return false;
}

/// `C:blocksort.c:619-704` (`mainSimpleSort`) — shell sort with the
/// `mainGtU` full-substring compare, three copies unrolled per iteration.
fn mainSimpleSort(
    ptr: []u32,
    block: []const u8,
    quadrant: []const u16,
    nblock: u32,
    lo: i32,
    hi: i32,
    d: i32,
    budget: *i64,
) void {
    const big_n: i32 = hi - lo + 1;
    if (big_n < 2) return;

    var hp: usize = 0;
    while (shell_incs[hp] < @as(u32, @intCast(big_n))) hp += 1;
    hp -= 1;
    while (true) {
        const h: i32 = @intCast(shell_incs[hp]);
        var i: i32 = lo + h;
        while (true) {
            // copy 1
            if (i > hi) break;
            var v = ptr[@intCast(i)];
            var j: i32 = i;
            while (mainGtU(
                ptr[@intCast(j - h)] + @as(u32, @intCast(d)),
                v + @as(u32, @intCast(d)),
                block,
                quadrant,
                nblock,
                budget,
            )) {
                ptr[@intCast(j)] = ptr[@intCast(j - h)];
                j -= h;
                if (j <= lo + h - 1) break;
            }
            ptr[@intCast(j)] = v;
            i += 1;

            // copy 2
            if (i > hi) break;
            v = ptr[@intCast(i)];
            j = i;
            while (mainGtU(
                ptr[@intCast(j - h)] + @as(u32, @intCast(d)),
                v + @as(u32, @intCast(d)),
                block,
                quadrant,
                nblock,
                budget,
            )) {
                ptr[@intCast(j)] = ptr[@intCast(j - h)];
                j -= h;
                if (j <= lo + h - 1) break;
            }
            ptr[@intCast(j)] = v;
            i += 1;

            // copy 3
            if (i > hi) break;
            v = ptr[@intCast(i)];
            j = i;
            while (mainGtU(
                ptr[@intCast(j - h)] + @as(u32, @intCast(d)),
                v + @as(u32, @intCast(d)),
                block,
                quadrant,
                nblock,
                budget,
            )) {
                ptr[@intCast(j)] = ptr[@intCast(j - h)];
                j -= h;
                if (j <= lo + h - 1) break;
            }
            ptr[@intCast(j)] = v;
            i += 1;

            if (budget.* < 0) return;
        }
        if (hp == 0) break;
        hp -= 1;
    }
}

fn mmed3(a_in: u8, b_in: u8, c: u8) u8 {
    var a = a_in;
    var b = b_in;
    if (a > b) {
        const t = a;
        a = b;
        b = t;
    }
    if (b > c) {
        b = c;
        if (a > b) b = a;
    }
    return b;
}

fn mswap(ptr: []u32, p1: i32, p2: i32) void {
    const tmp = ptr[@intCast(p1)];
    ptr[@intCast(p1)] = ptr[@intCast(p2)];
    ptr[@intCast(p2)] = tmp;
}

/// `C:blocksort.c:507-511` (`mvswap`) — swap `count` consecutive entries.
fn mvswap(ptr: []u32, p1_in: i32, p2_in: i32, count_in: i32) void {
    var p1 = p1_in;
    var p2 = p2_in;
    var count = count_in;
    while (count > 0) {
        mswap(ptr, p1, p2);
        p1 += 1;
        p2 += 1;
        count -= 1;
    }
}

/// `C:blocksort.c:537-681` (`mainQSort3`) — the 3-way quicksort over block
/// bytes at depth `d`, dropping into `mainSimpleSort` below the size/depth
/// thresholds.
fn mainQSort3(
    ptr: []u32,
    block: []const u8,
    quadrant: []const u16,
    nblock: u32,
    lo_st: i32,
    hi_st: i32,
    d_st: i32,
    budget: *i64,
) void {
    var stack_lo: [main_qsort_stack_size]i32 = undefined;
    var stack_hi: [main_qsort_stack_size]i32 = undefined;
    var stack_d: [main_qsort_stack_size]i32 = undefined;
    var next_lo: [3]i32 = undefined;
    var next_hi: [3]i32 = undefined;
    var next_d: [3]i32 = undefined;
    var sp: usize = 0;

    stack_lo[sp] = lo_st;
    stack_hi[sp] = hi_st;
    stack_d[sp] = d_st;
    sp += 1;

    while (sp > 0) {
        assert(sp < main_qsort_stack_size - 2);
        sp -= 1;
        const lo = stack_lo[sp];
        const hi = stack_hi[sp];
        const d = stack_d[sp];
        if (hi - lo < main_qsort_small_thresh or d > main_qsort_depth_thresh) {
            mainSimpleSort(ptr, block, quadrant, nblock, lo, hi, d, budget);
            if (budget.* < 0) return;
            continue;
        }

        const med = mmed3(
            block[ptr[@intCast(lo)] + @as(u32, @intCast(d))],
            block[ptr[@intCast(hi)] + @as(u32, @intCast(d))],
            block[ptr[@intCast((lo + hi) >> 1)] + @as(u32, @intCast(d))],
        );

        var un_lo: i32 = lo;
        var lt_lo: i32 = lo;
        var un_hi: i32 = hi;
        var gt_hi: i32 = hi;

        while (true) {
            while (true) {
                if (un_lo > un_hi) break;
                const diff: i32 = @as(i32, block[ptr[@intCast(un_lo)] + @as(u32, @intCast(d))]) -
                    @as(i32, med);
                if (diff == 0) {
                    mswap(ptr, un_lo, lt_lo);
                    lt_lo += 1;
                    un_lo += 1;
                    continue;
                }
                if (diff > 0) break;
                un_lo += 1;
            }
            while (true) {
                if (un_lo > un_hi) break;
                const diff: i32 = @as(i32, block[ptr[@intCast(un_hi)] + @as(u32, @intCast(d))]) -
                    @as(i32, med);
                if (diff == 0) {
                    mswap(ptr, un_hi, gt_hi);
                    gt_hi -= 1;
                    un_hi -= 1;
                    continue;
                }
                if (diff < 0) break;
                un_hi -= 1;
            }
            if (un_lo > un_hi) break;
            mswap(ptr, un_lo, un_hi);
            un_lo += 1;
            un_hi -= 1;
        }

        if (gt_hi < lt_lo) {
            stack_lo[sp] = lo;
            stack_hi[sp] = hi;
            stack_d[sp] = d + 1;
            sp += 1;
            continue;
        }

        var nn: i32 = @min(lt_lo - lo, un_lo - lt_lo);
        mvswap(ptr, lo, un_lo - nn, nn);
        var mm: i32 = @min(hi - gt_hi, gt_hi - un_hi);
        mvswap(ptr, un_lo, hi - mm + 1, mm);

        nn = lo + un_lo - lt_lo - 1;
        mm = hi - (gt_hi - un_hi) + 1;

        next_lo[0] = lo;
        next_hi[0] = nn;
        next_d[0] = d;
        next_lo[1] = mm;
        next_hi[1] = hi;
        next_d[1] = d;
        next_lo[2] = nn + 1;
        next_hi[2] = mm - 1;
        next_d[2] = d + 1;

        // C:blocksort.c:650-661 — sort the three subranges by decreasing
        // size before pushing, so the stack stays shallow.
        if (next_hi[0] - next_lo[0] < next_hi[1] - next_lo[1]) {
            swapNext(&next_lo, &next_hi, &next_d, 0, 1);
        }
        if (next_hi[1] - next_lo[1] < next_hi[2] - next_lo[2]) {
            swapNext(&next_lo, &next_hi, &next_d, 1, 2);
        }
        if (next_hi[0] - next_lo[0] < next_hi[1] - next_lo[1]) {
            swapNext(&next_lo, &next_hi, &next_d, 0, 1);
        }

        var p: usize = 0;
        while (p < 3) : (p += 1) {
            stack_lo[sp] = next_lo[p];
            stack_hi[sp] = next_hi[p];
            stack_d[sp] = next_d[p];
            sp += 1;
        }
    }
}

fn swapNext(lo: *[3]i32, hi: *[3]i32, d: *[3]i32, a: usize, b: usize) void {
    const t_lo = lo[a];
    lo[a] = lo[b];
    lo[b] = t_lo;
    const t_hi = hi[a];
    hi[a] = hi[b];
    hi[b] = t_hi;
    const t_d = d[a];
    d[a] = d[b];
    d[b] = t_d;
}

fn bigFreq(ftab: []const u32, bucket: usize) u32 {
    return ftab[(bucket + 1) << 8] - ftab[bucket << 8];
}

/// `C:blocksort.c:710-1031` (`mainSort`) — the main sort: 2-byte radix
/// sort, big-bucket ordering by frequency, small-bucket quicksort with the
/// reference's pointer-scanning step, and quadrant updates. Returns with the
/// sort abandoned (and `budget.* < 0`) when the work budget runs out.
fn mainSort(
    ptr: []u32,
    block: []u8,
    quadrant: []u16,
    ftab: []u32,
    nblock: u32,
    budget: *i64,
) void {
    const n: i32 = @intCast(nblock);

    // C:blocksort.c:734-765 — the 2-byte frequency table, unrolled by four
    // as in the reference (the order is observable only through ftab
    // arithmetic, which is exact integer addition).
    for (0..65537) |i| ftab[i] = 0;
    var j: u32 = @as(u32, block[0]) << 8;
    var i: i32 = n - 1;
    while (i >= 3) : (i -= 4) {
        quadrant[@intCast(i)] = 0;
        j = (j >> 8) | (@as(u32, block[@intCast(i)]) << 8);
        ftab[j] += 1;
        quadrant[@intCast(i - 1)] = 0;
        j = (j >> 8) | (@as(u32, block[@intCast(i - 1)]) << 8);
        ftab[j] += 1;
        quadrant[@intCast(i - 2)] = 0;
        j = (j >> 8) | (@as(u32, block[@intCast(i - 2)]) << 8);
        ftab[j] += 1;
        quadrant[@intCast(i - 3)] = 0;
        j = (j >> 8) | (@as(u32, block[@intCast(i - 3)]) << 8);
        ftab[j] += 1;
    }
    while (i >= 0) : (i -= 1) {
        quadrant[@intCast(i)] = 0;
        j = (j >> 8) | (@as(u32, block[@intCast(i)]) << 8);
        ftab[j] += 1;
    }

    // C:blocksort.c:768-771 — the block's first `overshoot` bytes are copied
    // to the comparison tail; the quadrant tail is zeroed.
    for (0..overshoot) |k| {
        block[@as(usize, @intCast(n)) + k] = block[k];
        quadrant[@as(usize, @intCast(n)) + k] = 0;
    }

    // C:blocksort.c:776-808 — complete the initial 2-byte radix sort.
    for (1..65537) |k| ftab[k] += ftab[k - 1];
    var s: u32 = @as(u32, block[0]) << 8;
    i = n - 1;
    while (i >= 3) : (i -= 4) {
        s = (s >> 8) | (@as(u32, block[@intCast(i)]) << 8);
        var slot: u32 = ftab[s] - 1;
        ftab[s] = slot;
        ptr[slot] = @intCast(i);
        s = (s >> 8) | (@as(u32, block[@intCast(i - 1)]) << 8);
        slot = ftab[s] - 1;
        ftab[s] = slot;
        ptr[slot] = @intCast(i - 1);
        s = (s >> 8) | (@as(u32, block[@intCast(i - 2)]) << 8);
        slot = ftab[s] - 1;
        ftab[s] = slot;
        ptr[slot] = @intCast(i - 2);
        s = (s >> 8) | (@as(u32, block[@intCast(i - 3)]) << 8);
        slot = ftab[s] - 1;
        ftab[s] = slot;
        ptr[slot] = @intCast(i - 3);
    }
    while (i >= 0) : (i -= 1) {
        s = (s >> 8) | (@as(u32, block[@intCast(i)]) << 8);
        const slot: u32 = ftab[s] - 1;
        ftab[s] = slot;
        ptr[slot] = @intCast(i);
    }

    // C:blocksort.c:817-851 — order the big buckets from smallest to
    // largest by their total frequency (shell sort).
    var big_done: [256]bool = @splat(false);
    var running_order: [256]u8 = undefined;
    for (0..256) |k| {
        big_done[k] = false;
        running_order[k] = @intCast(k);
    }
    var h: i32 = 1;
    while (true) {
        h = 3 * h + 1;
        if (h > 256) break;
    }
    while (true) {
        h = @divTrunc(h, 3);
        var ii: i32 = h;
        while (ii <= 255) : (ii += 1) {
            const vv = running_order[@intCast(ii)];
            var jj: i32 = ii;
            while (jj >= h and
                bigFreq(ftab, running_order[@intCast(jj - h)]) >
                    bigFreq(ftab, vv))
            {
                running_order[@intCast(jj)] = running_order[@intCast(jj - h)];
                jj -= h;
            }
            running_order[@intCast(jj)] = vv;
        }
        if (h == 1) break;
    }

    // C:blocksort.c:856-960 — process the big buckets in that order.
    var bucket_no: i32 = 0;
    while (bucket_no <= 255) : (bucket_no += 1) {
        const ss: u32 = running_order[@intCast(bucket_no)];

        // Step 1: quicksort any still-unsorted small bucket [ss, j].
        var jj: u32 = 0;
        while (jj <= 255) : (jj += 1) {
            if (jj != ss) {
                const sb: usize = (@as(usize, ss) << 8) + jj;
                if ((ftab[sb] & set_mask) == 0) {
                    const lo: i32 = @intCast(ftab[sb] & clear_mask);
                    const hi: i32 = @as(i32, @intCast(ftab[sb + 1] & clear_mask)) - 1;
                    if (hi > lo) {
                        mainQSort3(ptr, block, quadrant, nblock, lo, hi, 2, budget);
                        if (budget.* < 0) return;
                    }
                }
                ftab[sb] |= set_mask;
            }
        }

        assert(!big_done[ss]);

        // Step 2: scan the sorted big bucket to synthesise the order of
        // the small buckets [t, ss].
        var copy_start: [256]i32 = undefined;
        var copy_end: [256]i32 = undefined;
        for (0..256) |k| {
            copy_start[k] = @intCast(ftab[(k << 8) + ss] & clear_mask);
            copy_end[k] = @as(i32, @intCast(ftab[(k << 8) + ss + 1] & clear_mask)) - 1;
        }
        {
            var scan: i32 = @intCast(ftab[@as(usize, ss) << 8] & clear_mask);
            while (scan < copy_start[ss]) : (scan += 1) {
                var k: i32 = @as(i32, @intCast(ptr[@intCast(scan)])) - 1;
                if (k < 0) k += n;
                const c1 = block[@intCast(k)];
                if (!big_done[c1]) {
                    ptr[@intCast(copy_start[c1])] = @intCast(k);
                    copy_start[c1] += 1;
                }
            }
            var scan2: i32 = @as(i32, @intCast(ftab[(@as(usize, ss) + 1) << 8] &
                clear_mask)) - 1;
            while (scan2 > copy_end[ss]) : (scan2 -= 1) {
                var k: i32 = @as(i32, @intCast(ptr[@intCast(scan2)])) - 1;
                if (k < 0) k += n;
                const c1 = block[@intCast(k)];
                if (!big_done[c1]) {
                    ptr[@intCast(copy_end[c1])] = @intCast(k);
                    copy_end[c1] -= 1;
                }
            }
        }
        assert(copy_start[ss] - 1 == copy_end[ss] or
            (copy_start[ss] == 0 and copy_end[ss] == n - 1));

        for (0..256) |k| ftab[(k << 8) + ss] |= set_mask;

        // Step 3: mark the bucket done and update its quadrant values.
        big_done[ss] = true;
        if (bucket_no < 255) {
            const bb_start: i32 = @intCast(ftab[@as(usize, ss) << 8] & clear_mask);
            const bb_size: i32 = @as(i32, @intCast(ftab[(@as(usize, ss) + 1) << 8] &
                clear_mask)) - bb_start;
            var shifts: i32 = 0;
            while ((bb_size >> @intCast(shifts)) > 65534) shifts += 1;
            var qpos: i32 = bb_size - 1;
            while (qpos >= 0) : (qpos -= 1) {
                const a2update: u32 = ptr[@intCast(bb_start + qpos)];
                const q_val: u16 = @intCast(qpos >> @intCast(shifts));
                quadrant[a2update] = q_val;
                if (a2update < overshoot) {
                    quadrant[@as(u32, a2update) + nblock] = q_val;
                }
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Tests. Spec: C:bzlib.c:216-329 (RLE1), C:blocksort.c (both sort paths),
// C:compress.c:120-231 (MTF/RLE2). The sort, MTF, and Huffman expectations
// were read from libbzip2 1.0.8 compiled against the same inputs (its
// `BZ2_blockSort`, `generateMTFValues`, `sendMTFValues`, and
// `BZ2_hbMakeCodeLengths`), so they pin the exact reference order.
// ---------------------------------------------------------------------------

/// Run `blockSort` over `input` with heap workspace and check the reference's
/// `origPtr` and (when given) full sorted order.
fn expectSort(input: []const u8, want_orig: u32, want_ptr: ?[]const u32) !void {
    const allocator = testing.allocator;
    const n = input.len;
    const work_words = @max(n, (n + overshoot + 3) / 4);
    const work = try allocator.alloc(u32, work_words);
    defer allocator.free(work);
    const ptr = try allocator.alloc(u32, n);
    defer allocator.free(ptr);
    const quadrant = try allocator.alloc(u16, n + overshoot);
    defer allocator.free(quadrant);
    const ftab = try allocator.alloc(u32, 65537);
    defer allocator.free(ftab);
    const block = @as([*]u8, @ptrCast(work.ptr))[0 .. work.len * 4];
    for (input, 0..) |byte, i| block[i] = byte;

    const orig = blockSort(ptr, block, work, quadrant, ftab, @intCast(n), default_work_factor);
    try testing.expectEqual(want_orig, orig);
    if (want_ptr) |want| try testing.expectEqualSlices(u32, want, ptr[0..n]);
    // The block bytes survive either sort path (fallbackSort reconstructs
    // them at C:blocksort.c:313-322).
    try testing.expectEqualSlices(u8, input, block[0..n]);
}

test "encode_bwt: RLE1 runs match the reference's pair encoding" {
    // C:bzlib.c:236-284 — runs 1..3 literal, 4..255 as four bytes plus the
    // count, a 256-run split into 255 + 1, and the count byte in in_use.
    var block: [256]u8 = undefined;
    var in_use: [256]bool = @splat(false);
    var nblock: u32 = 0;
    var crc: u32 = crc32.initial;
    var rle: Rle1 = .init();

    // "aaab" -> a a a b (run 3 literal, b literal).
    const input_a = [_]u8{ 'a', 'a', 'a', 'b' };
    for (input_a) |b| rle.feed(b, &block, &nblock, &crc, &in_use);
    rle.flushPending(&block, &nblock, &crc, &in_use);
    try testing.expectEqualSlices(u8, "aaab", block[0..nblock]);
    try testing.expectEqual(@as(u32, 4), nblock);
    try testing.expectEqual(crc32.hash("aaab"), crc32.final(crc));
    try testing.expect(in_use['a'] and in_use['b']);
    try testing.expect(rle.isEmpty());

    // "a" * 4 -> a a a a 0 (count byte 0 in use).
    nblock = 0;
    crc = crc32.initial;
    in_use = @splat(false);
    rle = .init();
    var k: usize = 0;
    while (k < 4) : (k += 1) rle.feed('a', &block, &nblock, &crc, &in_use);
    rle.flushPending(&block, &nblock, &crc, &in_use);
    try testing.expectEqualSlices(u8, &[_]u8{ 'a', 'a', 'a', 'a', 0 }, block[0..nblock]);
    try testing.expect(in_use[0]);
    try testing.expectEqual(crc32.hash("aaaa"), crc32.final(crc));

    // "a" * 255 -> a a a a 251 (count 251).
    nblock = 0;
    crc = crc32.initial;
    in_use = @splat(false);
    rle = .init();
    var run: [255]u8 = @splat('a');
    for (&run) |b| rle.feed(b, &block, &nblock, &crc, &in_use);
    rle.flushPending(&block, &nblock, &crc, &in_use);
    try testing.expectEqual(@as(u32, 5), nblock);
    try testing.expectEqualSlices(u8, &[_]u8{ 'a', 'a', 'a', 'a', 251 }, block[0..5]);
    try testing.expect(in_use[251]);
    try testing.expectEqual(crc32.hash(&run), crc32.final(crc));

    // "a" * 256 -> 255-run then a pending 1-run: a a a a 251 a.
    nblock = 0;
    crc = crc32.initial;
    in_use = @splat(false);
    rle = .init();
    var run256: [256]u8 = @splat('a');
    for (&run256) |b| rle.feed(b, &block, &nblock, &crc, &in_use);
    rle.flushPending(&block, &nblock, &crc, &in_use);
    try testing.expectEqual(@as(u32, 6), nblock);
    try testing.expectEqualSlices(u8, &[_]u8{ 'a', 'a', 'a', 'a', 251, 'a' }, block[0..6]);
    try testing.expectEqual(crc32.hash(&run256), crc32.final(crc));

    // A pending run is not flushed until flushPending or a differing byte
    // (C:bzlib.c:288-329).
    nblock = 0;
    crc = crc32.initial;
    in_use = @splat(false);
    rle = .init();
    rle.feed('x', &block, &nblock, &crc, &in_use);
    try testing.expectEqual(@as(u32, 0), nblock);
    try testing.expect(!rle.isEmpty());
    rle.feed('y', &block, &nblock, &crc, &in_use);
    try testing.expectEqualSlices(u8, "x", block[0..1]);
    try testing.expectEqual(@as(u32, 1), nblock);
    rle.flushPending(&block, &nblock, &crc, &in_use);
    try testing.expectEqualSlices(u8, "xy", block[0..2]);
}

test "encode_bwt: MTF/RLE2 symbols match the reference's encoding" {
    // C:compress.c:120-231 — the reference's generateMTFValues on "banana"
    // with sorted order [5,3,1,0,4,2]: the last-column bytes are the
    // predecessors block[ptr[i]-1] = n,n,b,a,a,a; used bytes a(0),b(1),n(2);
    // the symbols are [3, 0, 3, 3, 1, 4] (nMTF 6, EOB 4).
    {
        const block = "banana";
        const ptr = [_]u32{ 5, 3, 1, 0, 4, 2 };
        var in_use: [256]bool = @splat(false);
        for (block) |b| in_use[b] = true;
        var unseq: [256]u8 = undefined;
        var mtfv: [16]u16 = undefined;
        var freq: [common.max_alpha_size]i32 = @splat(0);
        const result = generateMtfValues(&ptr, block, &in_use, &unseq, &mtfv, &freq);
        try testing.expectEqual(@as(u32, 3), result.n_in_use);
        try testing.expectEqual(@as(u8, 0), unseq['a']);
        try testing.expectEqual(@as(u8, 1), unseq['b']);
        try testing.expectEqual(@as(u8, 2), unseq['n']);
        try testing.expectEqual(@as(u32, 6), result.n_mtf);
        try testing.expectEqualSlices(u16, &[_]u16{ 3, 0, 3, 3, 1, 4 }, mtfv[0..6]);
        const want_freq = [_]i32{ 1, 1, 0, 3, 1 };
        for (want_freq, 0..) |want, i| try testing.expectEqual(want, freq[i]);
    }

    // "abababab": published sorted order [6,4,2,0,7,5,3,1]; the symbols are
    // [2, 0, 0, 2, 0, 0, 3] with frequencies [4, 0, 2, 1].
    {
        const block = "abababab";
        const ptr = [_]u32{ 6, 4, 2, 0, 7, 5, 3, 1 };
        var in_use: [256]bool = @splat(false);
        for (block) |b| in_use[b] = true;
        var unseq: [256]u8 = undefined;
        var mtfv: [16]u16 = undefined;
        var freq: [common.max_alpha_size]i32 = @splat(0);
        const result = generateMtfValues(&ptr, block, &in_use, &unseq, &mtfv, &freq);
        try testing.expectEqual(@as(u32, 2), result.n_in_use);
        try testing.expectEqual(@as(u32, 7), result.n_mtf);
        try testing.expectEqualSlices(u16, &[_]u16{ 2, 0, 0, 2, 0, 0, 3 }, mtfv[0..7]);
        try testing.expectEqual(@as(i32, 4), freq[0]);
        try testing.expectEqual(@as(i32, 0), freq[1]);
        try testing.expectEqual(@as(i32, 2), freq[2]);
        try testing.expectEqual(@as(i32, 1), freq[3]);
    }

    // "abba" * 5: sorted order [19,15,11,7,3,16,12,8,4,0,18,14,10,6,2,
    // 17,13,9,5,1]; symbols [2,1,0,2,1,0,2,1,0,2,1,0,3].
    {
        const block = repeat.repeatString("abba", 5);
        const ptr = [_]u32{
            19, 15, 11, 7, 3, 16, 12, 8, 4, 0,
            18, 14, 10, 6, 2, 17, 13, 9, 5, 1,
        };
        var in_use: [256]bool = @splat(false);
        for (block) |b| in_use[b] = true;
        var unseq: [256]u8 = undefined;
        var mtfv: [64]u16 = undefined;
        var freq: [common.max_alpha_size]i32 = @splat(0);
        const result = generateMtfValues(&ptr, block, &in_use, &unseq, &mtfv, &freq);
        try testing.expectEqual(@as(u32, 2), result.n_in_use);
        try testing.expectEqual(@as(u32, 13), result.n_mtf);
        const want = [_]u16{ 2, 1, 0, 2, 1, 0, 2, 1, 0, 2, 1, 0, 3 };
        try testing.expectEqualSlices(u16, &want, mtfv[0..13]);
        try testing.expectEqual(@as(i32, 4), freq[0]);
        try testing.expectEqual(@as(i32, 4), freq[1]);
        try testing.expectEqual(@as(i32, 4), freq[2]);
        try testing.expectEqual(@as(i32, 1), freq[3]);
    }
}

test "encode_bwt: fallbackSort matches the reference on small blocks" {
    // C:blocksort.c:212-329 — blocks under 10000 symbols take fallbackSort.
    // ptr/origPtr read from libbzip2 1.0.8's BZ2_blockSort.
    try expectSort("banana", 3, &[_]u32{ 5, 3, 1, 0, 4, 2 });
    try expectSort("abababab", 3, &[_]u32{ 6, 4, 2, 0, 7, 5, 3, 1 });
    try expectSort(
        repeat.repeatString("abba", 5),
        9,
        &[_]u32{
            19, 15, 11, 7, 3, 16, 12, 8, 4, 0,
            18, 14, 10, 6, 2, 17, 13, 9, 5, 1,
        },
    );
    // 8192 bytes of the shared text shape (still under the 10000 threshold).
    const phrase = "the quick brown fox jumps over the lazy dog. ";
    var text: [8192]u8 = undefined;
    for (0..text.len) |i| text[i] = phrase[i % phrase.len];
    try expectSort(&text, 6735, null);
}

test "encode_bwt: mainSort matches the reference's origPtr on large blocks" {
    // C:blocksort.c:710-1031 — blocks >= 10000 symbols take mainSort (or
    // fallbackSort if its work budget runs out). The periodic "abba" row is
    // the tie-order trap: mainSort places origPtr at 3407 (class rows
    // 2501..5001); descending-tie ordering would put it at 5001.
    {
        const abba = try testing.allocator.alloc(u8, 10004);
        defer testing.allocator.free(abba);
        const pattern = "abba";
        for (0..abba.len) |i| abba[i] = pattern[i % pattern.len];
        try expectSort(abba, 3407, null);
    }
    {
        const ab = try testing.allocator.alloc(u8, 10002);
        defer testing.allocator.free(ab);
        const pattern = "ab";
        for (0..ab.len) |i| ab[i] = pattern[i % pattern.len];
        try expectSort(ab, 5000, null);
    }
    {
        const mix = try testing.allocator.alloc(u8, 10004);
        defer testing.allocator.free(mix);
        for (mix, 0..) |*byte, i| byte.* = @intCast((i * 37 + 11) % 256);
        try expectSort(mix, 468, null);
    }
    {
        const cycle = try testing.allocator.alloc(u8, 10004);
        defer testing.allocator.free(cycle);
        for (cycle, 0..) |*byte, i| byte.* = @intCast(i % 251);
        try expectSort(cycle, 39, null);
    }
}
