//! The encoder parameter rules shared by the quality classes (RFC 7932
//! §9.1, §9.2): the CLI's automatic window ladder, the reference's
//! meta-block bound, and the below-block-split input-block size.
//!
//! Ported from google/brotli v1.2.1 `c/tools/brotli.c` and `c/enc/quality.h`
//! (`THIRD_PARTY.md`).

/// The CLI's automatic window (`c/tools/brotli.c`): the smallest `lgwin` in
/// 10..24 whose §9.1 window bound `(1 << lgwin) - 16` holds the whole input.
/// This is the pin the one-shot is byte-identical to at every quality.
pub fn windowBitsFor(input_len: usize) u6 {
    var lgwin: u6 = 10;
    while (lgwin < 24 and (@as(usize, 1) << @intCast(lgwin)) - 16 < input_len) lgwin += 1;
    return lgwin;
}

/// The reference's `MaxMetablockSize`: `1 << min(ComputeRbBits, 24)` where
/// `ComputeRbBits` is `1 + max(lgwin, lgblock)`.
pub fn maxMetablockSize(lgwin: u6) usize {
    const rb_bits = 1 + @max(@as(usize, lgwin), @as(usize, 14));
    return @as(usize, 1) << @intCast(@min(rb_bits, 24));
}

/// The input block size: the reference's `lgblock` is 14 below the
/// block-split qualities, so it feeds the matcher 16-KiB blocks.
pub const input_block_size = 1 << 14;
