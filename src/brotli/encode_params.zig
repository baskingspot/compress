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

/// The input block size at a computed `lgblock`: the reference's
/// `InputBlockSize`, `1 << lgblock`.
pub fn inputBlockSize(lgblock: u6) usize {
    return @as(usize, 1) << lgblock;
}

/// The reference's `ComputeLgBlock` for the block-splitting qualities
/// (`q4`..`q9`): 16, except that at `q9` a window wider than 16 bits raises
/// it to `min(18, lgwin)` (RFC 7932's meta-block structure permits at most
/// 24 bits of meta-block length).
pub fn computeLgBlock(quality: u4, lgwin: u6) u6 {
    var lgblock: u6 = 16;
    if (quality >= 9 and lgwin > lgblock) {
        lgblock = @intCast(@min(@as(usize, 18), @as(usize, lgwin)));
    }
    return lgblock;
}

/// The reference's `MaxMetablockSize` at an explicit `lgblock`:
/// `1 << min(1 + max(lgwin, lgblock), 24)`.
pub fn maxMetablockSizeFor(lgwin: u6, lgblock: u6) usize {
    const rb_bits = 1 + @max(@as(usize, lgwin), @as(usize, lgblock));
    return @as(usize, 1) << @intCast(@min(rb_bits, 24));
}

/// The reference's `LiteralSpreeLengthForSparseSearch`: 64 below `q9`, 512
/// at `q9` and above.
pub fn spreeLength(quality: u4) usize {
    return if (quality < 9) 64 else 512;
}

/// The hasher class `ChooseHasher` selects.
pub const HasherKind = enum {
    h4,
    h54,
    h5,
    h6,
    h40,
    h41,
    h42,
    h58,
    h68,
};

/// The resolved `BrotliHasherParams`.
pub const HasherSpec = struct {
    kind: HasherKind,
    bucket_bits: u6,
    block_bits: u6,
    num_last_distances: u6,
};

/// The reference's `ChooseHasher` at `quality.h` v1.2.1, with
/// `BROTLI_MAX_SIMD_QUALITY` 6 (GCC/Clang on x86_64 and aarch64: the
/// `__builtin_ctzll` branch, no MSVC `_M_X64`). Only `q4`..`q9` call it.
pub fn chooseHasher(quality: u4, lgwin: u6, size_hint: usize) HasherSpec {
    if (quality == 4 and size_hint >= (1 << 20)) {
        return .{ .kind = .h54, .bucket_bits = 20, .block_bits = 0, .num_last_distances = 0 };
    }
    if (quality < 5) {
        return .{ .kind = .h4, .bucket_bits = 17, .block_bits = 0, .num_last_distances = 0 };
    }
    if (lgwin <= 16) {
        const kind: HasherKind = if (quality < 7) .h40 else if (quality < 9) .h41 else .h42;
        const num_last: u6 = if (quality < 7) 4 else if (quality < 9) 10 else 16;
        return .{
            .kind = kind,
            .bucket_bits = 15,
            .block_bits = 0,
            .num_last_distances = num_last,
        };
    }
    const large = size_hint >= (1 << 20) and lgwin >= 19;
    const block_bits: u6 = @intCast(quality - 1);
    const num_last: u6 = if (quality < 7) 4 else if (quality < 9) 10 else 16;
    if (large) {
        return .{
            .kind = if (quality <= 6) .h68 else .h6,
            .bucket_bits = 15,
            .block_bits = block_bits,
            .num_last_distances = num_last,
        };
    }
    return .{
        .kind = if (quality <= 6) .h58 else .h5,
        .bucket_bits = if (quality < 7) 14 else 15,
        .block_bits = block_bits,
        .num_last_distances = num_last,
    };
}
