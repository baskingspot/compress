//! The zstd encoder's post-sequence block splitter — the C's
//! `ZSTD_deriveBlockSplits` / `ZSTD_compressBlock_splitBlock`
//! (`zstd_compress.c:4050-4354`): one parser block's token stream is
//! recursively bisected while its sequence count is at least 300, keeping a
//! split only when the estimated compressed size of the two halves is
//! strictly below the whole. The estimates come from the C's
//! `ZSTD_buildBlockEntropyStats` + `ZSTD_estimateBlockSize` ladder, so this
//! module ports the entropy-statistics size estimator too.
//!
//! The splitter runs only when the resolved parameters have a `btopt` or
//! higher strategy and an effective `windowLog >= 17`
//! (`ZSTD_resolveBlockSplitterMode`, `zstd_compress.c:248-252`). It decides
//! how many blocks one parser block becomes; the block layer emits the
//! partitions and reconciles the repeat offsets across them
//! (`ZSTD_seqStore_resolveOffCodes`).
//!
//! Format: docs/specs/rfc8878-zstd.txt §3.1.1.2 (the block chain),
//! §3.1.1.5 (the repeat offsets).
//! Lineage: facebook/zstd v1.5.7 `zstd_compress.c` (`ZSTD_deriveBlockSplits`,
//! `ZSTD_buildBlockEntropyStats`, `ZSTD_estimateBlockSize`); attribution in
//! THIRD_PARTY.md.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const common = @import("common.zig");
const literals_compress = @import("literals_compress.zig");
const match_compress = @import("match_compress.zig");
const sequences_compress = @import("sequences_compress.zig");

/// `MIN_SEQUENCES_BLOCK_SPLITTING` (`zstd_compress.c:4229`): a chunk with
/// fewer sequences is never split further.
pub const min_sequences_block_splitting: usize = 300;

/// `ZSTD_MAX_NB_BLOCK_SPLITS` (`zstd_compress_internal.h:460`): the largest
/// number of internal split points the recursion records. The partition
/// table holds the split points plus the closing `nbSeq` sentinel; the
/// extra slot keeps the C's post-recursion record safe even if the cap is
/// reached mid-tree (where the C would overrun its 196-entry array).
pub const max_nb_block_splits: usize = 196;
pub const partitions_len: usize = max_nb_block_splits + 2;

/// One derived chunk of a block's token stream: its literals (including the
/// trailing literals only when the chunk reaches the block's end) and its
/// sequences.
pub const Chunk = struct {
    literals: []const u8,
    sequences: []const sequences_compress.Sequence,
};

/// `ZSTD_deriveSeqStoreChunk` (`zstd_compress.c:4004-4035`): the chunk
/// `[start, end)` of `store`'s sequences, with its literals slice advanced
/// over the earlier sequences' literals; a chunk that reaches the end
/// carries the block's trailing literals too.
pub fn chunkOf(store: *const match_compress.Store, start: usize, end: usize) Chunk {
    assert(start <= end);
    assert(end <= store.sequence_count);
    const literal_start = literalOffset(store, start);
    const literal_end: usize = if (end == store.sequence_count)
        store.literals_len
    else
        literal_start + literalsIn(store, start, end);
    return chunkAt(store, start, end, literal_start, literal_end);
}

/// The chunk view for known literal offsets (`ZSTD_deriveSeqStoreChunk`'s
/// pointer arithmetic, done on offsets).
fn chunkAt(
    store: *const match_compress.Store,
    start: usize,
    end: usize,
    literal_start: usize,
    literal_end: usize,
) Chunk {
    assert(literal_start <= literal_end);
    assert(literal_end <= store.literals_len);
    return .{
        .literals = store.literals[literal_start..literal_end],
        .sequences = store.sequences[start..end],
    };
}

/// The literal offset at a sequence index: the sum of the literals of the
/// sequences before it.
fn literalOffset(store: *const match_compress.Store, index: usize) usize {
    var total: usize = 0;
    for (store.sequences[0..index]) |sequence| total += sequence.literals_length;
    return total;
}

/// `ZSTD_buildEntropyStatisticsAndEstimateSubBlockSize` +
/// `ZSTD_estimateBlockSize` (`zstd_compress.c:3948-3999,3930-3946`): the
/// estimated compressed block size (block header included) of one chunk
/// against the frame's previous entropy state. `null` when the C's stats
/// builders would return an error.
pub fn estimateChunkSize(
    chunk: Chunk,
    literals_state: *const literals_compress.State,
    sequences_state: *const sequences_compress.State,
    strategy: common.Strategy,
) ?usize {
    if (chunk.sequences.len == 0) return null;
    const literals_size = literals_compress.estimateBlockSize(
        chunk.literals,
        literals_state,
        strategy,
    ) orelse return null;
    const sequences_size = sequences_compress.estimateBlockSize(
        chunk.sequences,
        sequences_state,
        strategy,
    ) orelse return null;
    return literals_size + sequences_size + 3;
}

/// The recursion's running state: the split locations and how many have
/// been recorded.
const Splits = struct {
    locations: *[partitions_len]u32,
    idx: usize,
};

/// `ZSTD_deriveBlockSplitsHelper` (`zstd_compress.c:4245-4287`): estimate
/// the whole chunk and its halves; when the halves are strictly smaller,
/// recurse on both sides and record the midpoint. Estimation errors stop
/// the search at this node without splitting.
fn deriveBlockSplitsHelper(
    splits: *Splits,
    start_idx: usize,
    end_idx: usize,
    literal_start: usize,
    literal_end: usize,
    store: *const match_compress.Store,
    literals_state: *const literals_compress.State,
    sequences_state: *const sequences_compress.State,
    strategy: common.Strategy,
) void {
    assert(end_idx >= start_idx);
    if (end_idx - start_idx < min_sequences_block_splitting or
        splits.idx >= max_nb_block_splits)
    {
        return;
    }
    const mid_idx = (start_idx + end_idx) / 2;
    const mid_literal = literal_start + literalsIn(store, start_idx, mid_idx);
    const full = chunkAt(store, start_idx, end_idx, literal_start, literal_end);
    const first = chunkAt(store, start_idx, mid_idx, literal_start, mid_literal);
    const second = chunkAt(store, mid_idx, end_idx, mid_literal, literal_end);
    const estimated_original =
        estimateChunkSize(full, literals_state, sequences_state, strategy) orelse return;
    const estimated_first =
        estimateChunkSize(first, literals_state, sequences_state, strategy) orelse return;
    const estimated_second =
        estimateChunkSize(second, literals_state, sequences_state, strategy) orelse return;
    if (estimated_first + estimated_second < estimated_original) {
        deriveBlockSplitsHelper(
            splits,
            start_idx,
            mid_idx,
            literal_start,
            mid_literal,
            store,
            literals_state,
            sequences_state,
            strategy,
        );
        splits.locations[splits.idx] = @intCast(mid_idx);
        splits.idx += 1;
        deriveBlockSplitsHelper(
            splits,
            mid_idx,
            end_idx,
            mid_literal,
            literal_end,
            store,
            literals_state,
            sequences_state,
            strategy,
        );
    }
}

/// The literal bytes carried by `sequences[start..end)`.
fn literalsIn(store: *const match_compress.Store, start: usize, end: usize) usize {
    var total: usize = 0;
    for (store.sequences[start..end]) |sequence| total += sequence.literals_length;
    return total;
}

/// `ZSTD_deriveBlockSplits` (`zstd_compress.c:4298-4309`): fill `partitions`
/// with the split locations followed by `store.sequence_count` at index
/// `num_splits`, and return the number of split points (equivalently, the
/// number of partitions minus one).
pub fn deriveBlockSplits(
    store: *const match_compress.Store,
    literals_state: *const literals_compress.State,
    sequences_state: *const sequences_compress.State,
    strategy: common.Strategy,
    partitions: *[partitions_len]u32,
) usize {
    const sequence_count = store.sequence_count;
    if (sequence_count <= 4) return 0;
    var splits: Splits = .{ .locations = partitions, .idx = 0 };
    deriveBlockSplitsHelper(
        &splits,
        0,
        sequence_count,
        0,
        store.literals_len,
        store,
        literals_state,
        sequences_state,
        strategy,
    );
    // The sentinel end of the last partition: `nbSeq` sits at index
    // `num_splits`.
    assert(splits.idx < partitions_len);
    splits.locations[splits.idx] = @intCast(sequence_count);
    return splits.idx;
}

// ---------------------------------------------------------------------------
// Tests. Spec: docs/specs/rfc8878-zstd.txt §3.1.1.2 (a block chain is made
// of independently decodable blocks), §3.1.1.5 (the repeat offsets).
// The tests pin the chunk derivation's literal arithmetic and the estimator's
// monotonicity on a flat input (a homogeneous block is not split into
// smaller identical-shape chunks).
// ---------------------------------------------------------------------------

test "chunkOf slices sequences and literals at the C's boundaries" {
    const sequences_compress_local = sequences_compress;
    var literal_storage: [64]u8 = undefined;
    var sequence_storage: [8]sequences_compress_local.Sequence = undefined;
    var store: match_compress.Store = .init(&literal_storage, &sequence_storage);
    // Three sequences with 2, 3, 1 literals; trailing literals 4.
    const source = "aa" ++ "bbb" ++ "c" ++ "dddd";
    store.append(source, 0, 2, 5, 4);
    store.append(source, 2, 5, 5, 4);
    store.append(source, 5, 6, 5, 4);
    store.appendTrailing(source, 6, 10);
    try testing.expectEqual(@as(usize, 10), store.literals_len);
    try testing.expectEqual(@as(usize, 3), store.sequence_count);
    const full = chunkOf(&store, 0, 3);
    try testing.expectEqualSlices(u8, source, full.literals);
    try testing.expectEqual(@as(usize, 3), full.sequences.len);
    const middle = chunkOf(&store, 1, 2);
    try testing.expectEqualSlices(u8, "bbb", middle.literals);
    try testing.expectEqual(@as(usize, 1), middle.sequences.len);
    const tail = chunkOf(&store, 1, 3);
    try testing.expectEqualSlices(u8, "bbbcdddd", tail.literals);
    try testing.expectEqual(@as(usize, 2), tail.sequences.len);
}

test "the splitter does not split a homogeneous chunk" {
    var literal_storage: [131072]u8 = undefined;
    var sequence_storage: [350]sequences_compress.Sequence = undefined;
    var store: match_compress.Store = .init(&literal_storage, &sequence_storage);
    // 350 identical-shape sequences: the estimator sees two halves whose
    // combined estimate equals the whole (same entropy per byte), so the
    // strict "<" check declines every split.
    for (0..350) |index| {
        const position = index * 4;
        literal_storage[position..][0..4].* = "abcd".*;
        store.sequences[index] = .{
            .literals_length = 4,
            .match_length = 4,
            .offset_value = 4,
        };
    }
    store.literals_len = 350 * 4;
    store.sequence_count = 350;
    var literals_state: literals_compress.State = .empty;
    var sequences_state: sequences_compress.State = .empty;
    var partitions: [partitions_len]u32 = undefined;
    const num_splits = deriveBlockSplits(
        &store,
        &literals_state,
        &sequences_state,
        .btopt,
        &partitions,
    );
    try testing.expectEqual(@as(usize, 0), num_splits);
    try testing.expectEqual(@as(u32, 350), partitions[0]);
}
