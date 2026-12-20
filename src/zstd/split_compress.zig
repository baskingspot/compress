//! The zstd encoder's pre-block splitter — the C's `ZSTD_optimalBlockSize`
//! (`zstd_compress.c:4550-4583`) over `ZSTD_splitBlock`'s two strategies
//! (`zstd_preSplit.c`). Once a frame has saved at least 3 bytes net, a full
//! 128-KiB block is offered to the splitter: the fast strategy resolves
//! `splitLevels[ZSTD_fast] = 0` -> `ZSTD_splitBlock_fromBorders` (512-byte
//! end and middle histograms), and dfast resolves `splitLevels[ZSTD_dfast] =
//! 1` -> `ZSTD_splitBlock_byChunks` at level 0 (the 43-byte sampling rate at
//! `hashLog` 8, cutting at the first 8-KiB chunk boundary whose byte
//! fingerprint is too different from the block's past). Both strategies are
//! ported; the level-2 slice added the border splitter, which the fast rows
//! of levels 1 and 2 share.
//!
//! The splitter changes block *boundaries* only; every byte still goes
//! through the same ladder, so a split block is just a shorter block and the
//! frame decodes identically. It is not output-neutral, though: it decides
//! how many blocks a frame carries, which is why the class's byte parity
//! depends on it.
//!
//! Format: docs/specs/rfc8878-zstd.txt §3.1.1.2 (the block chain).
//! Lineage: facebook/zstd v1.5.7 `zstd_preSplit.c`; attribution in
//! THIRD_PARTY.md.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const fastmem = @import("fastmem");

const common = @import("common.zig");

/// `CHUNKSIZE` (`zstd_preSplit.c:153`): the splitter's granularity. Every
/// candidate boundary is a multiple of this.
const chunk_size: usize = 8 * 1024;

/// `HASHLOG_MAX` (`zstd_preSplit.c:31`): the fingerprint's widest table,
/// 1024 slots. The by-chunks levels use `hashLog` 8, 9, or 10
/// (`zstd_preSplit.c:154-188`).
const hash_log_max: u5 = 10;
const hash_size_max: usize = 1 << hash_log_max;

/// `KNUTH` (`zstd_preSplit.c:33`): the 2-byte hash's multiplier for
/// `hashLog > 8`.
const knuth: u32 = 0x9e37_79b9;

/// The by-chunks records: `(sampling rate, hashLog)` for levels 0-3
/// (`zstd_preSplit.c:153-188`): 43/8 (dfast), 11/9 (greedy, lazy), 5/10
/// (lazy2, btlazy2), 1/10 (btopt and above).
const chunk_records = [4]struct { rate: usize, hash_log: u5 }{
    .{ .rate = 43, .hash_log = 8 },
    .{ .rate = 11, .hash_log = 9 },
    .{ .rate = 5, .hash_log = 10 },
    .{ .rate = 1, .hash_log = 10 },
};

/// `THRESHOLD_PENALTY` (`zstd_preSplit.c:25`): the comparison's starting
/// penalty, which relaxes by one per chunk until it reaches zero.
const threshold_penalty: i32 = 3;

/// `THRESHOLD_PENALTY_RATE` / `THRESHOLD_BASE` (`zstd_preSplit.c:23-24`).
const threshold_penalty_rate: u64 = 16;
const threshold_base: u64 = threshold_penalty_rate - 2;

/// A byte-distribution fingerprint (`zstd_preSplit.c:37-40`): the sampled
/// positions' counts per hash slot, and the sample count the C tracks
/// separately (`addEvents_generic`'s `limit / samplingRate`, which is one
/// less than the loop's increment count when the chunk does not divide).
/// The C's struct always holds `HASHTABLESIZE` slots; only the first
/// `1 << hashLog` are ever touched.
const Fingerprint = struct {
    events: [hash_size_max]u32 = @splat(0),
    nb_events: usize = 0,
};

/// `FPStats` (`zstd_preSplit.c:41-44`): the accumulated past and the current
/// chunk.
const Stats = struct {
    past: Fingerprint = .{},
    new: Fingerprint = .{},
};

/// `hash2` (`zstd_preSplit.c:35-42`): at `hashLog` 8 the hash is the first
/// byte; above it, the 2-byte little-endian value times KNUTH, top bits.
inline fn hash2(bytes: []const u8, position: usize, hash_log: u5) usize {
    assert(position < bytes.len);
    if (hash_log == 8) return bytes[position];
    assert(position + 2 <= bytes.len);
    const word: u32 = common.readInt(u16, bytes[position..][0..2]);
    const shift: u5 = @intCast(32 - @as(u6, hash_log));
    return @intCast((word *% knuth) >> shift);
}

/// `recordFingerprint_generic` (`zstd_preSplit.c:70-77`): zero the live
/// slots, then count the sampled positions' 2-byte hashes. `src.len` is
/// `chunk_size`.
fn recordFingerprint(fingerprint: *Fingerprint, src: []const u8, rate: usize, hash_log: u5) void {
    assert(src.len == chunk_size);
    const hash_size: usize = @as(usize, 1) << hash_log;
    fastmem.set(u32, fingerprint.events[0..hash_size], 0);
    fingerprint.nb_events = 0;
    // `limit = srcSize - HASHLENGTH + 1`: 2-byte hashes need one byte of
    // slack.
    const limit = src.len - 1;
    var n: usize = 0;
    while (n < limit) : (n += rate) {
        fingerprint.events[hash2(src, n, hash_log)] += 1;
    }
    // The C's count, not the loop's: `limit / samplingRate`.
    fingerprint.nb_events = limit / rate;
}

/// `fpDistance` (`zstd_preSplit.c:118-130`) at the level's `hashLog`: the
/// sum over slots of the cross-product difference, in 64-bit arithmetic.
fn fpDistance(a: *const Fingerprint, b: *const Fingerprint, hash_log: u5) u64 {
    const hash_size: usize = @as(usize, 1) << hash_log;
    var distance: u64 = 0;
    for (0..hash_size) |n| {
        const left = @as(i64, a.events[n]) * @as(i64, @intCast(b.nb_events));
        const right = @as(i64, b.events[n]) * @as(i64, @intCast(a.nb_events));
        const difference = left - right;
        distance += @intCast(if (difference < 0) -difference else difference);
    }
    return distance;
}

/// `compareFingerprints` (`zstd_preSplit.c:135-147`): whether the new chunk
/// differs from the past by at least the threshold — `deviation >=
/// p50 * (THRESHOLD_BASE + penalty) / THRESHOLD_PENALTY_RATE`.
fn compareFingerprints(
    ref: *const Fingerprint,
    new: *const Fingerprint,
    penalty: i32,
    hash_log: u5,
) bool {
    assert(ref.nb_events > 0);
    assert(new.nb_events > 0);
    const p50 = @as(u64, ref.nb_events) * @as(u64, new.nb_events);
    const deviation = fpDistance(ref, new, hash_log);
    const threshold = p50 * @as(u64, @intCast(@as(i64, threshold_base) + penalty)) /
        threshold_penalty_rate;
    return deviation >= threshold;
}

/// `mergeEvents` (`zstd_preSplit.c:149-156`): fold the new chunk into the
/// past. The C loops all `HASHTABLESIZE` slots; slots past the live table
/// stay zero.
fn mergeEvents(acc: *Fingerprint, new: *const Fingerprint) void {
    for (&acc.events, new.events) |*slot, count| slot.* += count;
    acc.nb_events += new.nb_events;
}

/// `ZSTD_splitBlock_byChunks` (`zstd_preSplit.c:158-190`) at a resolved
/// by-chunks level 0-3: the first 8-KiB chunk boundary whose chunk
/// fingerprint differs too much from the accumulated past, or `block.len`
/// when the whole block is one fingerprint.
pub fn splitBlockByChunksAt(block: []const u8, level: u2) usize {
    assert(block.len == 128 * 1024);
    const record = chunk_records[level];
    var stats: Stats = .{};
    recordFingerprint(&stats.past, block[0..chunk_size], record.rate, record.hash_log);
    var penalty: i32 = threshold_penalty;
    var pos: usize = chunk_size;
    while (pos <= block.len - chunk_size) : (pos += chunk_size) {
        recordFingerprint(&stats.new, block[pos..][0..chunk_size], record.rate, record.hash_log);
        if (compareFingerprints(&stats.past, &stats.new, penalty, record.hash_log)) return pos;
        mergeEvents(&stats.past, &stats.new);
        if (penalty > 0) penalty -= 1;
    }
    return block.len;
}

/// `ZSTD_splitBlock_byChunks` at dfast's resolved level 0
/// (`zstd_preSplit.c:158-190`), the level the landed dfast rows use.
pub fn splitBlockByChunks(block: []const u8) usize {
    return splitBlockByChunksAt(block, 0);
}

/// `SEGMENT_SIZE` (`zstd_preSplit.c:194`): the border splitter's histogram
/// window at each end of the block (and around its middle).
const segment_size: usize = 512;

/// Add every byte of `src` to the fingerprint's histogram (`HIST_add`,
/// `zstd_preSplit.c:195-196` sets `nbEvents` to the segment size, not a
/// sample count). `src.len` is `segment_size`.
fn countBytes(fingerprint: *Fingerprint, src: []const u8) void {
    assert(src.len == segment_size);
    for (src) |byte| fingerprint.events[byte] += 1;
    fingerprint.nb_events = src.len;
}

/// `ZSTD_splitBlock_fromBorders` (`zstd_preSplit.c:194-226`), the fast
/// strategy's splitter: compare the 512-byte histograms at the block's two
/// ends; if they differ by the threshold, locate the middle 512-byte
/// histogram against both ends and pick 64 KiB (a tie within a third of the
/// segment pair's square), 32 KiB (closer to the end), or 96 KiB (closer to
/// the beginning).
pub fn splitBlockFromBorders(block: []const u8) usize {
    assert(block.len == 128 * 1024);
    var past: Fingerprint = .{};
    var new: Fingerprint = .{};
    countBytes(&past, block[0..segment_size]);
    countBytes(&new, block[block.len - segment_size ..][0..segment_size]);
    if (!compareFingerprints(&past, &new, 0, 8)) return block.len;
    var middle: Fingerprint = .{};
    const middle_start = block.len / 2 - segment_size / 2;
    countBytes(&middle, block[middle_start..][0..segment_size]);
    const dist_from_begin = fpDistance(&past, &middle, 8);
    const dist_from_end = fpDistance(&new, &middle, 8);
    const min_distance: u64 = segment_size * segment_size / 3;
    const difference = @as(i64, @intCast(dist_from_begin)) -
        @as(i64, @intCast(dist_from_end));
    const abs_difference: u64 = @intCast(if (difference < 0) -difference else difference);
    if (abs_difference < min_distance) return 64 * 1024;
    return if (dist_from_begin > dist_from_end) 32 * 1024 else 96 * 1024;
}

/// `ZSTD_optimalBlockSize` (`zstd_compress.c:4550-4583`): the block size to
/// emit for a chunk of `remaining` bytes at `source[chunk_start..]`, given
/// the frame's running `savings` (`consumed - produced`, the header
/// included). The pre-splitter resolves through `splitLevels[strategy]`:
/// fast runs `fromBorders`, dfast runs `byChunks` at level 0; the greedy and
/// lazy strategies' `byChunks` levels arrive with those levels.
///
/// `block_size_max` is the frame's block size, `min(128 KiB, 1 << window_log)`;
/// the splitter only ever sees full 128-KiB blocks (`srcSize < 128 KB ||
/// blockSizeMax < 128 KB` returns the plain size) and only once the frame has
/// saved at least 3 bytes net.
pub fn optimalBlockSize(
    strategy: common.Strategy,
    source: []const u8,
    chunk_start: usize,
    remaining: usize,
    block_size_max: usize,
    savings: i64,
) usize {
    const full: usize = 128 * 1024;
    if (remaining < full or block_size_max < full) return @min(remaining, block_size_max);
    // "do not split incompressible data though: require verified savings to
    // allow pre-splitting. Note: as a consequence, the first full block is
    // not split."
    if (savings < 3) return full;
    return switch (strategy) {
        .fast => splitBlockFromBorders(source[chunk_start..][0..full]),
        .dfast => splitBlockByChunksAt(source[chunk_start..][0..full], 0),
        .greedy, .lazy => splitBlockByChunksAt(source[chunk_start..][0..full], 1),
        .lazy2, .btlazy2 => splitBlockByChunksAt(source[chunk_start..][0..full], 2),
        .btopt, .btultra, .btultra2 => splitBlockByChunksAt(source[chunk_start..][0..full], 3),
    };
}

// ---------------------------------------------------------------------------
// Tests. Spec: docs/specs/rfc8878-zstd.txt §3.1.1.2 (block
// boundaries are decode boundaries). The splitter's own shape is pinned by
// the CLI: a block it cuts decodes to the same bytes, and the split position
// is a multiple of the 8-KiB chunk.
// ---------------------------------------------------------------------------

test "the chunk splitter cuts at an 8-KiB boundary, or not at all" {
    // The splitter's contract: a returned position is either the block's end
    // (no split) or a multiple of the chunk size, and every block it returns
    // is at least one chunk (the C's BLOCKSIZE_MIN discipline keeps the
    // pieces well above the format's minimum).
    var block: [128 * 1024]u8 = undefined;
    // A block whose two halves are very different: 64 KiB of one byte value,
    // then 64 KiB of random-ish bytes — the fingerprint comparison fires at
    // the first chunk boundary inside the second half.
    fastmem.set(u8, block[0 .. 64 * 1024], 0x5a);
    var rng: std.Random.DefaultPrng = .init(0x5CEBE1);
    for (block[64 * 1024 ..]) |*byte| byte.* = rng.random().int(u8);
    const split = splitBlockByChunks(&block);
    try testing.expect(split == block.len or split % chunk_size == 0);
    try testing.expect(split >= chunk_size);
    // The same bytes throughout: one fingerprint, no split.
    fastmem.set(u8, &block, 0x41);
    try testing.expectEqual(block.len, splitBlockByChunks(&block));
    // Two halves of one shape (an RLE run of one value, then of another): the
    // fingerprints differ from the boundary chunk on, so the cut lands at the
    // boundary — the first chunk that is not the past's shape.
    fastmem.set(u8, block[0 .. 64 * 1024], 0x41);
    fastmem.set(u8, block[64 * 1024 ..], 0x42);
    try testing.expectEqual(@as(usize, 64 * 1024), splitBlockByChunks(&block));
}

test "the border splitter picks 32, 64, or 96 KiB, or no split" {
    // `zstd_preSplit.c:194-226` — the fast strategy's splitter compares the
    // block's 512-byte end histograms, then places the middle 512 bytes.
    var block: [128 * 1024]u8 = undefined;
    // One byte value throughout: one histogram, no split.
    fastmem.set(u8, &block, 0x41);
    try testing.expectEqual(block.len, splitBlockFromBorders(&block));
    // Two halves of different values: the middle sits at the boundary, both
    // distances equal, so it splits in the middle.
    fastmem.set(u8, block[0 .. 64 * 1024], 0x41);
    fastmem.set(u8, block[64 * 1024 ..], 0x42);
    try testing.expectEqual(@as(usize, 64 * 1024), splitBlockFromBorders(&block));
    // The body matches the end: the middle is far from the beginning and
    // close to the end, so the cut is early.
    fastmem.set(u8, &block, 0x42);
    fastmem.set(u8, block[0..512], 0x41);
    try testing.expectEqual(@as(usize, 32 * 1024), splitBlockFromBorders(&block));
    // The body matches the beginning: the cut is late.
    fastmem.set(u8, &block, 0x41);
    fastmem.set(u8, block[block.len - 512 ..], 0x42);
    try testing.expectEqual(@as(usize, 96 * 1024), splitBlockFromBorders(&block));
}

test "the optimal block size obeys the savings and size gates" {
    var block: [128 * 1024]u8 = undefined;
    fastmem.set(u8, block[0 .. 64 * 1024], 0x5a);
    var rng: std.Random.DefaultPrng = .init(0x1234);
    for (block[64 * 1024 ..]) |*byte| byte.* = rng.random().int(u8);
    // A partial chunk, or a small block size, never reaches the splitter.
    try testing.expectEqual(
        @as(usize, 1024),
        optimalBlockSize(.dfast, &block, 0, 1024, 128 * 1024, 1000),
    );
    try testing.expectEqual(
        @as(usize, 64 * 1024),
        optimalBlockSize(.dfast, &block, 0, 128 * 1024, 64 * 1024, 1000),
    );
    // No verified savings: the full block, whatever the content.
    try testing.expectEqual(
        @as(usize, 128 * 1024),
        optimalBlockSize(.dfast, &block, 0, 128 * 1024, 128 * 1024, 2),
    );
    try testing.expectEqual(
        @as(usize, 128 * 1024),
        optimalBlockSize(.fast, &block, 0, 128 * 1024, 128 * 1024, 2),
    );
    // Each strategy dispatches to its own splitter once savings allow it.
    try testing.expectEqual(
        splitBlockByChunks(&block),
        optimalBlockSize(.dfast, &block, 0, 128 * 1024, 128 * 1024, 1000),
    );
    try testing.expectEqual(
        splitBlockFromBorders(&block),
        optimalBlockSize(.fast, &block, 0, 128 * 1024, 128 * 1024, 1000),
    );
}
