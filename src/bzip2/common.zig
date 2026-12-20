//! bzip2 format constants and tables, shared by the decoder layers.
//!
//! bzip2 has no published specification; the contract is libbzip2 1.0.8
//! (`docs/specs/README.md` records the absence). Constants cite the
//! reference source (`C:bzlib_private.h`) and Joe Tsai's descriptive format
//! document (`T §`).

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

/// `C:bzlib_private.h:108-111` — the stream header magic, `'B' 'Z' 'h'`.
pub const header_magic = "BZh";
/// `C:bzlib_private.h:108-113` — the level digit range, `'1'` through `'9'`.
pub const level_first = '1';
pub const level_last = '9';
/// `C:decompress.c:222-235` — the 48-bit block marker (the digits of pi).
pub const block_magic: u64 = 0x314159265359;
/// `C:decompress.c:588-599` — the 48-bit end-of-stream marker (sqrt(pi)).
pub const end_magic: u64 = 0x177245385090;
/// `C:bzlib_private.h:115` — the Huffman alphabet ceiling: 256 bytes plus
/// RUNA, RUNB, and EOB (258).
pub const max_alpha_size: usize = 258;
/// `C:bzlib_private.h:118-119` — the run-length symbols.
pub const runa: u16 = 0;
pub const runb: u16 = 1;
/// `C:bzlib_private.h:121` — the maximum number of Huffman trees.
pub const n_groups: usize = 6;
/// `C:bzlib_private.h:122` — symbols per Huffman selector group.
pub const group_size: usize = 50;
/// `C:bzlib_private.h:125` — `2 + 900000 / 50`; libbzip2 reads every wire
/// selector but stores and uses only this many (`C:decompress.c:291-306`).
pub const max_selectors: usize = 2 + 900_000 / group_size;
/// `C:bzlib_private.h:117` — libbzip2's table dimension (`BZ_MAX_CODE_LEN`).
/// Code lengths are at most 20; the reference zeroes this many table slots.
pub const max_code_len: usize = 23;
/// `C:decompress.c:91,327` — the decoder's longest accepted code length;
/// pre-1.0.3 encoders emitted up to 20, 1.0.3+ cap at 17.
pub const max_huffman_len: u8 = 20;
/// `C:decompress.c:358` — `100000 * level` is the largest block at level 9.
pub const min_block_size: u32 = 100_000;
pub const max_block_size: usize = 900_000;
/// The worst-case RLE1 expansion of a level-9 block: each 5 symbols
/// (`4 equal bytes` plus count 255) decode to 259 bytes, so
/// `259 * 900000 / 5 = 46,620,000` (`C:bzlib.c:536-682`; T §2.2.1.1).
pub const max_block_expansion: usize = 46_620_000;
/// `C:decompress.c:390-396` — the RLE2 run accumulator's 2 MiB guard.
pub const max_run_length: u32 = 2 * 1024 * 1024;

/// `C:decompress.c:263` — the early origPtr bound is `10 + 100000*level`.
pub fn earlyOrigPtrLimit(level: u8) u32 {
    assert(level >= 1);
    assert(level <= 9);
    return 10 + min_block_size * @as(u32, level);
}

/// `C:decompress.c:358` — the block symbol capacity for a stream level.
pub fn blockSize(level: u8) u32 {
    assert(level >= 1);
    assert(level <= 9);
    return min_block_size * @as(u32, level);
}

/// `C:randtable.c:26` — `BZ2_rNums[512]`, the randomized-block mask schedule
/// (`C:bzlib_private.h:129-149`). Entries are 1..1000.
pub const r_nums = [512]u16{
    619, 720, 127, 481, 931, 816, 813, 233, 566, 247,
    985, 724, 205, 454, 863, 491, 741, 242, 949, 214,
    733, 859, 335, 708, 621, 574, 73,  654, 730, 472,
    419, 436, 278, 496, 867, 210, 399, 680, 480, 51,
    878, 465, 811, 169, 869, 675, 611, 697, 867, 561,
    862, 687, 507, 283, 482, 129, 807, 591, 733, 623,
    150, 238, 59,  379, 684, 877, 625, 169, 643, 105,
    170, 607, 520, 932, 727, 476, 693, 425, 174, 647,
    73,  122, 335, 530, 442, 853, 695, 249, 445, 515,
    909, 545, 703, 919, 874, 474, 882, 500, 594, 612,
    641, 801, 220, 162, 819, 984, 589, 513, 495, 799,
    161, 604, 958, 533, 221, 400, 386, 867, 600, 782,
    382, 596, 414, 171, 516, 375, 682, 485, 911, 276,
    98,  553, 163, 354, 666, 933, 424, 341, 533, 870,
    227, 730, 475, 186, 263, 647, 537, 686, 600, 224,
    469, 68,  770, 919, 190, 373, 294, 822, 808, 206,
    184, 943, 795, 384, 383, 461, 404, 758, 839, 887,
    715, 67,  618, 276, 204, 918, 873, 777, 604, 560,
    951, 160, 578, 722, 79,  804, 96,  409, 713, 940,
    652, 934, 970, 447, 318, 353, 859, 672, 112, 785,
    645, 863, 803, 350, 139, 93,  354, 99,  820, 908,
    609, 772, 154, 274, 580, 184, 79,  626, 630, 742,
    653, 282, 762, 623, 680, 81,  927, 626, 789, 125,
    411, 521, 938, 300, 821, 78,  343, 175, 128, 250,
    170, 774, 972, 275, 999, 639, 495, 78,  352, 126,
    857, 956, 358, 619, 580, 124, 737, 594, 701, 612,
    669, 112, 134, 694, 363, 992, 809, 743, 168, 974,
    944, 375, 748, 52,  600, 747, 642, 182, 862, 81,
    344, 805, 988, 739, 511, 655, 814, 334, 249, 515,
    897, 955, 664, 981, 649, 113, 974, 459, 893, 228,
    433, 837, 553, 268, 926, 240, 102, 654, 459, 51,
    686, 754, 806, 760, 493, 403, 415, 394, 687, 700,
    946, 670, 656, 610, 738, 392, 760, 799, 887, 653,
    978, 321, 576, 617, 626, 502, 894, 679, 243, 440,
    680, 879, 194, 572, 640, 724, 926, 56,  204, 700,
    707, 151, 457, 449, 797, 195, 791, 558, 945, 679,
    297, 59,  87,  824, 713, 663, 412, 693, 342, 606,
    134, 108, 571, 364, 631, 212, 174, 643, 304, 329,
    343, 97,  430, 751, 497, 314, 983, 374, 822, 928,
    140, 206, 73,  263, 980, 736, 876, 478, 430, 305,
    170, 514, 364, 692, 829, 82,  855, 953, 676, 246,
    369, 970, 294, 750, 807, 827, 150, 790, 288, 923,
    804, 378, 215, 828, 592, 281, 565, 555, 710, 82,
    896, 831, 547, 261, 524, 462, 293, 465, 502, 56,
    661, 821, 976, 991, 658, 869, 905, 758, 745, 193,
    768, 550, 608, 933, 378, 286, 215, 979, 792, 961,
    61,  688, 793, 644, 986, 403, 106, 366, 905, 644,
    372, 567, 466, 434, 645, 210, 389, 550, 919, 135,
    780, 773, 635, 389, 707, 100, 626, 958, 165, 504,
    920, 176, 193, 713, 857, 265, 203, 50,  668, 108,
    645, 990, 626, 197, 510, 357, 358, 850, 858, 364,
    936, 638,
};

test "common: the pinned constants" {
    // C:bzlib_private.h:115-125, C:decompress.c:358, and T §2.2.1.1.
    try testing.expectEqual(@as(usize, 258), max_alpha_size);
    try testing.expectEqual(@as(usize, 6), n_groups);
    try testing.expectEqual(@as(usize, 50), group_size);
    try testing.expectEqual(@as(usize, 18_002), max_selectors);
    try testing.expectEqual(@as(usize, 900_000), max_block_size);
    try testing.expectEqual(@as(usize, 46_620_000), max_block_expansion);
    try testing.expectEqual(@as(u32, 900_000), blockSize(9));
    try testing.expectEqual(@as(u32, 100_010), earlyOrigPtrLimit(1));
    try testing.expectEqual(@as(u64, 0x314159265359), block_magic);
    try testing.expectEqual(@as(u64, 0x177245385090), end_magic);
}

test "common: rNums matches the reference schedule" {
    // C:randtable.c:26 — the table's endpoints and middle entries.
    try testing.expectEqual(@as(u16, 619), r_nums[0]);
    try testing.expectEqual(@as(u16, 247), r_nums[9]);
    try testing.expectEqual(@as(u16, 943), r_nums[161]);
    try testing.expectEqual(@as(u16, 638), r_nums[511]);
    for (r_nums) |entry| {
        try testing.expect(entry >= 1);
        try testing.expect(entry <= 1000);
    }
}
