//! The optimal-parse meta-block builder (RFC 7932 §6, §7.2, §7.3): the
//! reference's `BrotliBuildMetaBlock` — the `NPOSTFIX`/`NDIRECT` distance
//! search, the high-quality literal/command/distance block splitters
//! (`SplitByteVector`: random-sampled initial entropy codes, the Viterbi
//! `FindBlocks` walk, residual iteration, and pair-queue histogram
//! clustering), the context histograms, the clustered literal and distance
//! context maps, and the RLE histogram optimization.
//!
//! Ported from google/brotli v1.2.1 `c/enc/metablock.c`,
//! `c/enc/block_splitter.c`, `c/enc/block_splitter_inc.h`,
//! `c/enc/cluster.c`, `c/enc/cluster_inc.h`, `c/enc/histogram.c`,
//! `c/enc/histogram_inc.h`, and `c/enc/bit_cost_inc.h` (`THIRD_PARTY.md`).
//! The double arithmetic keeps the C evaluation order; the fixed `MyRand`
//! LCG is seeded 7.
//!
//! Format: docs/specs/rfc7932-brotli.txt. Attribution: THIRD_PARTY.md.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const fastmem = @import("fastmem");

const command_mod = @import("command.zig");
const context_mod = @import("context.zig");
const blocks = @import("encode_blocks.zig");
const hasher = @import("encode_hasher.zig");
const Window = hasher.Window;
const match = @import("encode_match.zig");
const math = @import("encode_math.zig");
const params = @import("encode_params.zig");

/// The reference's `kMaxLiteralHistograms`, `kMaxCommandHistograms`, and
/// the splitter constants (`block_splitter.c`).
const max_literal_histograms = 100;
const max_command_histograms = 50;
const max_distance_histograms = 50;
const literal_block_switch_cost: f64 = 28.1;
const command_block_switch_cost: f64 = 13.5;
const distance_block_switch_cost: f64 = 14.6;
const literal_stride_length = 70;
const command_stride_length = 40;
const distance_stride_length = 40;
const symbols_per_literal_histogram = 544;
const symbols_per_command_histogram = 530;
const symbols_per_distance_histogram = 544;
const min_length_for_block_splitting = 128;
const histograms_per_batch = 64;
const clusters_per_batch = 16;
const max_clusters = 256;

/// The reference's `BROTLI_NUM_HISTOGRAM_DISTANCE_SYMBOLS`.
pub const histogram_distance_symbols = 544;

/// One histogram: a fixed-width count array, its total, and its cached bit
/// cost.
fn HistogramData(comptime data_size: usize) type {
    return struct {
        pub const size = data_size;
        data: [data_size]u32,
        total_count: usize,
        bit_cost: f64,
    };
}

pub const HistogramLiteral = HistogramData(256);
pub const HistogramCommand = HistogramData(704);
pub const HistogramDistance = HistogramData(histogram_distance_symbols);

fn histClear(comptime H: type, h: *H) void {
    fastmem.set(u32, h.data[0..], 0);
    h.total_count = 0;
    h.bit_cost = std.math.inf(f64);
}

fn histAdd(comptime H: type, h: *H, value: usize) void {
    assert(value < H.size);
    h.data[value] += 1;
    h.total_count += 1;
}

fn histAddVector(comptime H: type, comptime D: type, h: *H, p: []const D, n: usize) void {
    assert(n <= p.len);
    h.total_count += n;
    for (p[0..n]) |value| h.data[@as(usize, value)] += 1;
}

fn histAddHistogram(comptime H: type, self: *H, other: *const H) void {
    self.total_count += other.total_count;
    for (0..H.size) |i| self.data[i] += other.data[i];
}

fn clearHistograms(comptime H: type, histograms: []H) void {
    for (histograms) |*h| histClear(H, h);
}

fn populationCost(comptime H: type, h: *const H) f64 {
    return math.populationCost(h.data[0..], h.total_count);
}

/// One block category's split: the block types and lengths, `num_blocks`
/// valid entries in the allocated slices.
// ast-grep-ignore: public-struct-field-default -- internal accumulator
pub const Split = struct {
    types: []u8 = &.{},
    lengths: []u32 = &.{},
    num_blocks: usize = 0,
    num_types: usize = 0,

    pub fn deinit(self: *Split, allocator: Allocator) void {
        freeOrEmpty(u8, allocator, self.types);
        freeOrEmpty(u32, allocator, self.lengths);
        self.* = undefined;
    }
};

fn allocOrEmpty(comptime T: type, allocator: Allocator, n: usize) error{OutOfMemory}![]T {
    if (n == 0) return &.{};
    return allocator.alloc(T, n);
}

fn freeOrEmpty(comptime T: type, allocator: Allocator, slice: []T) void {
    if (slice.len != 0) allocator.free(slice);
}

/// A growable array with the reference's `ENSURE_CAPACITY` growth rule
/// (double until enough room).
fn Growable(comptime T: type) type {
    return struct {
        const Self = @This();
        items: []T = &.{},
        len: usize = 0,

        fn ensure(self: *Self, allocator: Allocator, needed: usize) error{OutOfMemory}!void {
            if (self.items.len >= needed) return;
            var new_size: usize = if (self.items.len == 0) needed else self.items.len;
            if (new_size == 0) new_size = 1;
            while (new_size < needed) new_size *= 2;
            const new = try allocator.alloc(T, new_size);
            if (self.len != 0) fastmem.copy(T, new[0..self.len], self.items[0..self.len]);
            if (self.items.len != 0) allocator.free(self.items);
            self.items = new;
        }

        fn append(self: *Self, allocator: Allocator, value: T) error{OutOfMemory}!void {
            try self.ensure(allocator, self.len + 1);
            self.items[self.len] = value;
            self.len += 1;
        }

        fn deinit(self: *Self, allocator: Allocator) void {
            if (self.items.len != 0) allocator.free(self.items);
            self.* = undefined;
        }
    };
}

// ---------------------------------------------------------------------------
// SplitByteVector: initial entropy codes and the Viterbi block assignment
// ---------------------------------------------------------------------------

/// The reference's `MyRand`: the fixed 16807 LCG.
fn myRand(seed: *u32) u32 {
    seed.* *%= 16807;
    return seed.*;
}

/// The reference's `BitCost`: `-2.0` for an absent symbol, else `FastLog2`.
fn bitCost(count: u32) f64 {
    return if (count == 0) -2.0 else math.fastLog2(count);
}

fn initialEntropyCodes(
    comptime H: type,
    comptime D: type,
    data: []const D,
    length: usize,
    stride: usize,
    num_histograms: usize,
    histograms: []H,
) void {
    var seed: u32 = 7;
    const block_length = length / num_histograms;
    clearHistograms(H, histograms);
    for (0..num_histograms) |i| {
        var pos = length * i / num_histograms;
        if (i != 0) pos += myRand(&seed) % block_length;
        if (pos + stride >= length) pos = length - stride - 1;
        histAddVector(H, D, &histograms[i], data[pos..], stride);
    }
}

fn randomSample(
    comptime H: type,
    comptime D: type,
    seed: *u32,
    data: []const D,
    length: usize,
    stride_in: usize,
    sample: *H,
) void {
    var pos: usize = 0;
    var stride = stride_in;
    if (stride >= length) {
        stride = length;
    } else {
        pos = myRand(seed) % (length - stride + 1);
    }
    histAddVector(H, D, sample, data[pos..], stride);
}

fn refineEntropyCodes(
    comptime H: type,
    comptime D: type,
    data: []const D,
    length: usize,
    stride: usize,
    num_histograms: usize,
    histograms: []H,
    tmp: *H,
) void {
    const base_iters = 2 * length / stride + 100;
    var seed: u32 = 7;
    const iters = ((base_iters + num_histograms - 1) / num_histograms) * num_histograms;
    var iter: usize = 0;
    while (iter < iters) : (iter += 1) {
        histClear(H, tmp);
        randomSample(H, D, &seed, data, length, stride, tmp);
        histAddHistogram(H, &histograms[iter % num_histograms], tmp);
    }
}

/// The reference's `FindBlocks`: the Viterbi-like walk that assigns each
/// symbol to one of the histograms and returns the number of blocks (one
/// plus the traced-back switches).
fn findBlocks(
    comptime H: type,
    comptime D: type,
    data: []const D,
    length: usize,
    block_switch_bitcost: f64,
    num_histograms: usize,
    histograms: []const H,
    insert_cost: []f64,
    cost: []f64,
    switch_signal: []u8,
    block_id: []u8,
) usize {
    if (num_histograms <= 1) {
        fastmem.set(u8, block_id[0..length], 0);
        return 1;
    }
    const bitmap_len = (num_histograms + 7) >> 3;
    fastmem.set(f64, insert_cost[0 .. H.size * num_histograms], 0);
    for (0..num_histograms) |i| {
        insert_cost[i] = math.fastLog2(histograms[i].total_count);
    }
    var ai: usize = H.size;
    while (ai != 0) {
        ai -= 1;
        for (0..num_histograms) |j| {
            const current = insert_cost[j];
            insert_cost[ai * num_histograms + j] = current - bitCost(histograms[j].data[ai]);
        }
    }
    fastmem.set(f64, cost[0..num_histograms], 0);
    fastmem.set(u8, switch_signal[0 .. length * bitmap_len], 0);
    const prologue_length = 2000;
    const multiplier = 0.07 / 2000.0;
    var byte_ix: usize = 0;
    while (byte_ix < length) : (byte_ix += 1) {
        const ix = byte_ix * bitmap_len;
        const symbol: usize = data[byte_ix];
        const insert_cost_ix = symbol * num_histograms;
        var min_cost: f64 = 1e99;
        var block_switch_cost: f64 = block_switch_bitcost;
        for (0..num_histograms) |k| {
            cost[k] += insert_cost[insert_cost_ix + k];
            if (cost[k] < min_cost) {
                min_cost = cost[k];
                block_id[byte_ix] = @intCast(k);
            }
        }
        if (byte_ix < prologue_length) {
            block_switch_cost *= 0.77 + multiplier * @as(f64, @floatFromInt(byte_ix));
        }
        for (0..num_histograms) |k| {
            cost[k] -= min_cost;
            if (cost[k] >= block_switch_cost) {
                const mask: u8 = @intCast(@as(u32, 1) << @intCast(k & 7));
                cost[k] = block_switch_cost;
                switch_signal[ix + (k >> 3)] |= mask;
            }
        }
    }
    var num_blocks: usize = 1;
    byte_ix = length - 1;
    {
        var ix = byte_ix * bitmap_len;
        var cur_id = block_id[byte_ix];
        while (byte_ix > 0) {
            const mask: u8 = @intCast(@as(u32, 1) << @intCast(cur_id & 7));
            byte_ix -= 1;
            ix -= bitmap_len;
            if ((switch_signal[ix + (cur_id >> 3)] & mask) != 0) {
                if (cur_id != block_id[byte_ix]) {
                    cur_id = block_id[byte_ix];
                    num_blocks += 1;
                }
            }
            block_id[byte_ix] = cur_id;
        }
    }
    return num_blocks;
}

/// The reference's `RemapBlockIds`: renumber the used block ids densely in
/// order of first occurrence.
fn remapBlockIds(block_ids: []u8, new_id: []u16, num_histograms: usize) usize {
    const invalid: u16 = 256;
    var next_id: u16 = 0;
    for (0..num_histograms) |i| new_id[i] = invalid;
    for (block_ids) |id| {
        if (new_id[id] == invalid) {
            new_id[id] = next_id;
            next_id += 1;
        }
    }
    for (block_ids) |*id| {
        id.* = @intCast(new_id[id.*]);
    }
    return next_id;
}

/// The reference's `BuildBlockHistograms`.
fn buildBlockHistograms(
    comptime H: type,
    comptime D: type,
    data: []const D,
    block_ids: []const u8,
    num_histograms: usize,
    histograms: []H,
) void {
    clearHistograms(H, histograms[0..num_histograms]);
    for (data, 0..) |value, i| {
        histAdd(H, &histograms[block_ids[i]], value);
    }
}

// ---------------------------------------------------------------------------
// Clustering: the pair queue and `BrotliHistogramCombine`/`Remap`/`Reindex`
// ---------------------------------------------------------------------------

const HistogramPair = struct {
    idx1: u32,
    idx2: u32,
    cost_combo: f64,
    cost_diff: f64,
};

/// The reference's `HistogramPairIsLess` (a "worse than" order: higher
/// `cost_diff` ranks lower, ties by larger symbol span).
fn histogramPairIsLess(p1: HistogramPair, p2: HistogramPair) bool {
    if (p1.cost_diff != p2.cost_diff) return p1.cost_diff > p2.cost_diff;
    return (p1.idx2 - p1.idx1) > (p2.idx2 - p2.idx1);
}

/// The reference's `ClusterCostDiff`.
fn clusterCostDiff(size_a: usize, size_b: usize) f64 {
    const size_c = size_a + size_b;
    return @as(f64, @floatFromInt(size_a)) * math.fastLog2(size_a) +
        @as(f64, @floatFromInt(size_b)) * math.fastLog2(size_b) -
        @as(f64, @floatFromInt(size_c)) * math.fastLog2(size_c);
}

/// The reference's `BrotliCompareAndPushToQueue`: computes the bit cost
/// reduction of combining two clusters and pushes the pair into the
/// max-priority queue when it beats the threshold.
fn compareAndPushToQueue(
    comptime H: type,
    out: []H,
    tmp: *H,
    cluster_size: []const u32,
    idx1_in: u32,
    idx2_in: u32,
    max_num_pairs: usize,
    pairs: []HistogramPair,
    num_pairs: *usize,
) void {
    if (idx1_in == idx2_in) return;
    var idx1 = idx1_in;
    var idx2 = idx2_in;
    if (idx2 < idx1) {
        const swap = idx2;
        idx2 = idx1;
        idx1 = swap;
    }
    var p: HistogramPair = .{
        .idx1 = idx1,
        .idx2 = idx2,
        .cost_combo = 0,
        .cost_diff = 0.5 * clusterCostDiff(cluster_size[idx1], cluster_size[idx2]),
    };
    p.cost_diff -= out[idx1].bit_cost;
    p.cost_diff -= out[idx2].bit_cost;
    var is_good_pair = false;
    if (out[idx1].total_count == 0) {
        p.cost_combo = out[idx2].bit_cost;
        is_good_pair = true;
    } else if (out[idx2].total_count == 0) {
        p.cost_combo = out[idx1].bit_cost;
        is_good_pair = true;
    } else {
        const threshold: f64 = if (num_pairs.* == 0) 1e99 else @max(0.0, pairs[0].cost_diff);
        tmp.* = out[idx1];
        histAddHistogram(H, tmp, &out[idx2]);
        const cost_combo = populationCost(H, tmp);
        if (cost_combo < threshold - p.cost_diff) {
            p.cost_combo = cost_combo;
            is_good_pair = true;
        }
    }
    if (is_good_pair) {
        p.cost_diff += p.cost_combo;
        if (num_pairs.* > 0 and histogramPairIsLess(pairs[0], p)) {
            if (num_pairs.* < max_num_pairs) {
                pairs[num_pairs.*] = pairs[0];
                num_pairs.* += 1;
            }
            pairs[0] = p;
        } else if (num_pairs.* < max_num_pairs) {
            pairs[num_pairs.*] = p;
            num_pairs.* += 1;
        }
    }
}

/// The reference's `BrotliHistogramCombine`: greedily merges the pair with
/// the largest bit-cost reduction until none is below the threshold or the
/// cluster cap is reached.
fn histogramCombine(
    comptime H: type,
    out: []H,
    tmp: *H,
    cluster_size: []u32,
    symbols: []u32,
    clusters: []u32,
    pairs: []HistogramPair,
    num_clusters_in: usize,
    symbols_size: usize,
    max_clusters_limit: usize,
    max_num_pairs: usize,
) usize {
    var cost_diff_threshold: f64 = 0;
    var min_cluster_size: usize = 1;
    var num_pairs: usize = 0;
    var num_clusters = num_clusters_in;
    {
        var idx1: usize = 0;
        while (idx1 < num_clusters) : (idx1 += 1) {
            var idx2 = idx1 + 1;
            while (idx2 < num_clusters) : (idx2 += 1) {
                compareAndPushToQueue(
                    H,
                    out,
                    tmp,
                    cluster_size,
                    clusters[idx1],
                    clusters[idx2],
                    max_num_pairs,
                    pairs,
                    &num_pairs,
                );
            }
        }
    }
    while (num_clusters > min_cluster_size) {
        if (pairs[0].cost_diff >= cost_diff_threshold) {
            cost_diff_threshold = 1e99;
            min_cluster_size = max_clusters_limit;
            continue;
        }
        const best_idx1 = pairs[0].idx1;
        const best_idx2 = pairs[0].idx2;
        histAddHistogram(H, &out[best_idx1], &out[best_idx2]);
        out[best_idx1].bit_cost = pairs[0].cost_combo;
        cluster_size[best_idx1] += cluster_size[best_idx2];
        for (0..symbols_size) |i| {
            if (symbols[i] == best_idx2) symbols[i] = best_idx1;
        }
        for (0..num_clusters) |i| {
            if (clusters[i] == best_idx2) {
                var k = i;
                while (k + 1 < num_clusters) : (k += 1) clusters[k] = clusters[k + 1];
                break;
            }
        }
        num_clusters -= 1;
        // Remove pairs intersecting the combined pair from the queue.
        var copy_to_idx: usize = 0;
        var i: usize = 0;
        while (i < num_pairs) : (i += 1) {
            const p = pairs[i];
            if (p.idx1 == best_idx1 or p.idx2 == best_idx1 or
                p.idx1 == best_idx2 or p.idx2 == best_idx2)
            {
                continue;
            }
            if (histogramPairIsLess(pairs[0], p)) {
                const front = pairs[0];
                pairs[0] = p;
                pairs[copy_to_idx] = front;
            } else {
                pairs[copy_to_idx] = p;
            }
            copy_to_idx += 1;
        }
        num_pairs = copy_to_idx;
        // Push the new pairs formed with the combined histogram.
        for (0..num_clusters) |k| {
            compareAndPushToQueue(
                H,
                out,
                tmp,
                cluster_size,
                best_idx1,
                clusters[k],
                max_num_pairs,
                pairs,
                &num_pairs,
            );
        }
    }
    return num_clusters;
}

/// The reference's `BrotliHistogramBitCostDistance`.
fn histogramBitCostDistance(
    comptime H: type,
    histogram: *const H,
    candidate: *const H,
    tmp: *H,
) f64 {
    if (histogram.total_count == 0) return 0.0;
    tmp.* = histogram.*;
    histAddHistogram(H, tmp, candidate);
    return populationCost(H, tmp) - candidate.bit_cost;
}

/// The reference's `BrotliHistogramRemap`: pick the cheapest output
/// histogram for each input histogram (ties keep the last-used one) and
/// rebuild the output histograms from the assignment.
fn histogramRemap(
    comptime H: type,
    in: []const H,
    clusters: []const u32,
    num_clusters: usize,
    out: []H,
    tmp: *H,
    symbols: []u32,
) void {
    for (0..in.len) |i| {
        var best_out: u32 = if (i == 0) symbols[0] else symbols[i - 1];
        var best_bits = histogramBitCostDistance(H, &in[i], &out[best_out], tmp);
        for (0..num_clusters) |j| {
            const cur_bits = histogramBitCostDistance(H, &in[i], &out[clusters[j]], tmp);
            if (cur_bits < best_bits) {
                best_bits = cur_bits;
                best_out = clusters[j];
            }
        }
        symbols[i] = best_out;
    }
    for (0..num_clusters) |i| histClear(H, &out[clusters[i]]);
    for (0..in.len) |i| histAddHistogram(H, &out[symbols[i]], &in[i]);
}

/// The reference's `BrotliHistogramReindex`: renumber the used output
/// histograms canonically by first occurrence and return their count.
fn histogramReindex(
    comptime H: type,
    allocator: Allocator,
    out: []H,
    symbols: []u32,
    length: usize,
) error{OutOfMemory}!usize {
    const invalid: u32 = std.math.maxInt(u32);
    const new_index = try allocOrEmpty(u32, allocator, length);
    defer freeOrEmpty(u32, allocator, new_index);
    for (0..length) |i| new_index[i] = invalid;
    var next_index: u32 = 0;
    for (0..length) |i| {
        if (new_index[symbols[i]] == invalid) {
            new_index[symbols[i]] = next_index;
            next_index += 1;
        }
    }
    const tmp = try allocOrEmpty(H, allocator, next_index);
    defer freeOrEmpty(H, allocator, tmp);
    var written: usize = 0;
    for (0..length) |i| {
        const old = symbols[i];
        if (new_index[old] == written) {
            tmp[written] = out[old];
            written += 1;
        }
        symbols[i] = new_index[old];
    }
    for (0..written) |i| out[i] = tmp[i];
    return written;
}

/// The reference's `BrotliClusterHistograms`: pre-cluster batches of 64,
/// merge across batches, remap, and canonicalize. `in` and `out` are both
/// `in_size`-long; `out[0..out_size.*]` holds the result and
/// `symbols[0..in_size]` the map from input histogram to cluster.
fn clusterHistograms(
    comptime H: type,
    allocator: Allocator,
    in: []const H,
    max_histograms: usize,
    out: []H,
    out_size: *usize,
    symbols: []u32,
) error{OutOfMemory}!void {
    const in_size = in.len;
    const cluster_size = try allocOrEmpty(u32, allocator, in_size);
    defer freeOrEmpty(u32, allocator, cluster_size);
    const clusters = try allocOrEmpty(u32, allocator, in_size);
    defer freeOrEmpty(u32, allocator, clusters);
    var num_clusters: usize = 0;
    const pairs_capacity = histograms_per_batch * histograms_per_batch / 2;
    var pairs = try allocOrEmpty(HistogramPair, allocator, pairs_capacity + 1);
    var pairs_len: usize = pairs_capacity + 1;
    defer freeOrEmpty(HistogramPair, allocator, pairs);
    const tmp = try allocOrEmpty(H, allocator, 1);
    defer freeOrEmpty(H, allocator, tmp);
    for (0..in_size) |i| cluster_size[i] = 1;
    for (0..in_size) |i| {
        out[i] = in[i];
        out[i].bit_cost = populationCost(H, &in[i]);
        symbols[i] = @intCast(i);
    }
    var i: usize = 0;
    while (i < in_size) : (i += histograms_per_batch) {
        const num_to_combine = @min(in_size - i, histograms_per_batch);
        for (0..num_to_combine) |j| {
            clusters[num_clusters + j] = @intCast(i + j);
        }
        const num_new_clusters = histogramCombine(
            H,
            out,
            &tmp[0],
            cluster_size,
            symbols[i..],
            clusters[num_clusters..],
            pairs,
            num_to_combine,
            num_to_combine,
            max_histograms,
            pairs_capacity,
        );
        num_clusters += num_new_clusters;
    }
    {
        const max_num_pairs = @min(
            64 * num_clusters,
            (num_clusters / 2) * num_clusters,
        );
        if (pairs_len < max_num_pairs + 1) {
            var new_size = pairs_len;
            while (new_size < max_num_pairs + 1) new_size *= 2;
            const new_pairs = try allocOrEmpty(HistogramPair, allocator, new_size);
            freeOrEmpty(HistogramPair, allocator, pairs);
            pairs = new_pairs;
            pairs_len = new_size;
        }
        num_clusters = histogramCombine(
            H,
            out,
            &tmp[0],
            cluster_size,
            symbols,
            clusters,
            pairs,
            num_clusters,
            in_size,
            max_histograms,
            max_num_pairs,
        );
    }
    histogramRemap(H, in, clusters, num_clusters, out, &tmp[0], symbols);
    out_size.* = try histogramReindex(H, allocator, out, symbols, in_size);
}

// ---------------------------------------------------------------------------
// ClusterBlocks: the splitter's block-id clustering
// ---------------------------------------------------------------------------

fn clusterBlocks(
    comptime H: type,
    comptime D: type,
    allocator: Allocator,
    data: []const D,
    length: usize,
    num_blocks: usize,
    block_ids: []const u8,
    split: *Split,
) error{OutOfMemory}!void {
    const histogram_symbols = try allocOrEmpty(u32, allocator, num_blocks);
    defer freeOrEmpty(u32, allocator, histogram_symbols);
    const u32_ws = try allocOrEmpty(u32, allocator, num_blocks + 4 * histograms_per_batch);
    defer freeOrEmpty(u32, allocator, u32_ws);
    fastmem.set(u32, u32_ws, 0);
    const sizes = u32_ws[0..histograms_per_batch];
    const new_clusters = u32_ws[histograms_per_batch..][0..histograms_per_batch];
    const symbols = u32_ws[2 * histograms_per_batch ..][0..histograms_per_batch];
    const remap = u32_ws[3 * histograms_per_batch ..][0..histograms_per_batch];
    const block_lengths = u32_ws[4 * histograms_per_batch ..][0..num_blocks];

    const expected_num_clusters =
        clusters_per_batch * (num_blocks + histograms_per_batch - 1) / histograms_per_batch;
    var all_histograms: Growable(H) = .{};
    defer all_histograms.deinit(allocator);
    try all_histograms.ensure(allocator, expected_num_clusters);
    var cluster_size: Growable(u32) = .{};
    defer cluster_size.deinit(allocator);
    try cluster_size.ensure(allocator, expected_num_clusters);
    var num_clusters: usize = 0;

    const histograms = try allocOrEmpty(H, allocator, @min(num_blocks, histograms_per_batch));
    defer freeOrEmpty(H, allocator, histograms);
    var pairs = try allocOrEmpty(
        HistogramPair,
        allocator,
        histograms_per_batch * histograms_per_batch / 2 + 1,
    );
    var pairs_len: usize = histograms_per_batch * histograms_per_batch / 2 + 1;
    defer freeOrEmpty(HistogramPair, allocator, pairs);
    const tmp = try allocOrEmpty(H, allocator, 2);
    defer freeOrEmpty(H, allocator, tmp);
    var pos: usize = 0;

    // Convert the repeating block ids into run lengths.
    {
        var block_idx: usize = 0;
        for (0..length) |idx| {
            assert(block_idx < num_blocks);
            block_lengths[block_idx] += 1;
            if (idx + 1 == length or block_ids[idx] != block_ids[idx + 1]) {
                block_idx += 1;
            }
        }
    }

    // Pre-cluster batches of 64 blocks.
    var i: usize = 0;
    while (i < num_blocks) : (i += histograms_per_batch) {
        const num_to_combine = @min(num_blocks - i, histograms_per_batch);
        for (0..num_to_combine) |j| {
            const block_length = block_lengths[i + j];
            histClear(H, &histograms[j]);
            for (0..block_length) |_| {
                histAdd(H, &histograms[j], data[pos]);
                pos += 1;
            }
            histograms[j].bit_cost = populationCost(H, &histograms[j]);
            new_clusters[j] = @intCast(j);
            symbols[j] = @intCast(j);
            sizes[j] = 1;
        }
        const num_new_clusters = histogramCombine(
            H,
            histograms,
            &tmp[0],
            sizes,
            symbols,
            new_clusters,
            pairs,
            num_to_combine,
            num_to_combine,
            histograms_per_batch,
            histograms_per_batch * histograms_per_batch / 2,
        );
        try all_histograms.ensure(allocator, all_histograms.len + num_new_clusters);
        try cluster_size.ensure(allocator, cluster_size.len + num_new_clusters);
        for (0..num_new_clusters) |j| {
            all_histograms.items[all_histograms.len] = histograms[new_clusters[j]];
            all_histograms.len += 1;
            cluster_size.items[cluster_size.len] = sizes[new_clusters[j]];
            cluster_size.len += 1;
            remap[new_clusters[j]] = @intCast(j);
        }
        for (0..num_to_combine) |j| {
            histogram_symbols[i + j] = @intCast(num_clusters + remap[symbols[j]]);
        }
        num_clusters += num_new_clusters;
    }

    // Final clustering across all pre-clusters.
    {
        const max_num_pairs = @min(
            64 * num_clusters,
            (num_clusters / 2) * num_clusters,
        );
        if (pairs_len < max_num_pairs + 1) {
            var new_size = pairs_len;
            while (new_size < max_num_pairs + 1) new_size *= 2;
            const new_pairs = try allocOrEmpty(HistogramPair, allocator, new_size);
            freeOrEmpty(HistogramPair, allocator, pairs);
            pairs = new_pairs;
            pairs_len = new_size;
        }
    }
    const clusters = try allocOrEmpty(u32, allocator, num_clusters);
    defer freeOrEmpty(u32, allocator, clusters);
    for (0..num_clusters) |j| clusters[j] = @intCast(j);
    const final_max_pairs = @min(
        64 * num_clusters,
        (num_clusters / 2) * num_clusters,
    );
    const num_final_clusters = histogramCombine(
        H,
        all_histograms.items[0..all_histograms.len],
        &tmp[0],
        cluster_size.items[0..cluster_size.len],
        histogram_symbols,
        clusters,
        pairs,
        num_clusters,
        num_blocks,
        blocks.max_block_types,
        final_max_pairs,
    );

    // Assign every block to the best final histogram.
    const invalid_index = std.math.maxInt(u32);
    const new_index = try allocOrEmpty(u32, allocator, num_clusters);
    defer freeOrEmpty(u32, allocator, new_index);
    for (0..num_clusters) |j| new_index[j] = invalid_index;
    pos = 0;
    var next_index: u32 = 0;
    for (0..num_blocks) |block_ix| {
        histClear(H, &tmp[0]);
        for (0..block_lengths[block_ix]) |_| {
            histAdd(H, &tmp[0], data[pos]);
            pos += 1;
        }
        var best_out: u32 = if (block_ix == 0)
            histogram_symbols[0]
        else
            histogram_symbols[block_ix - 1];
        var best_bits = histogramBitCostDistance(
            H,
            &tmp[0],
            &all_histograms.items[best_out],
            &tmp[1],
        );
        for (0..num_final_clusters) |j| {
            const cur_bits = histogramBitCostDistance(
                H,
                &tmp[0],
                &all_histograms.items[clusters[j]],
                &tmp[1],
            );
            if (cur_bits < best_bits) {
                best_bits = cur_bits;
                best_out = clusters[j];
            }
        }
        histogram_symbols[block_ix] = best_out;
        if (new_index[best_out] == invalid_index) {
            new_index[best_out] = next_index;
            next_index += 1;
        }
    }

    // Rewrite the final block split.
    const types = try allocOrEmpty(u8, allocator, num_blocks);
    errdefer freeOrEmpty(u8, allocator, types);
    const lengths = try allocOrEmpty(u32, allocator, num_blocks);
    errdefer freeOrEmpty(u32, allocator, lengths);
    var cur_length: u32 = 0;
    var block_idx: usize = 0;
    var max_type: u8 = 0;
    for (0..num_blocks) |block_ix| {
        cur_length += block_lengths[block_ix];
        if (block_ix + 1 == num_blocks or
            histogram_symbols[block_ix] != histogram_symbols[block_ix + 1])
        {
            const id: u8 = @intCast(new_index[histogram_symbols[block_ix]]);
            types[block_idx] = id;
            lengths[block_idx] = cur_length;
            max_type = @max(max_type, id);
            cur_length = 0;
            block_idx += 1;
        }
    }
    split.* = .{
        .types = types,
        .lengths = lengths,
        .num_blocks = block_idx,
        .num_types = @as(usize, max_type) + 1,
    };
}

/// The reference's `SplitByteVector` for one histogram category: random
/// initial codes, random-sample refinement, the iterative Viterbi assignment
/// (3 iterations at q10, 10 at q11), and the block clustering.
fn splitByteVector(
    comptime H: type,
    comptime D: type,
    allocator: Allocator,
    data: []const D,
    symbols_per_histogram: usize,
    max_histograms: usize,
    sampling_stride_length: usize,
    block_switch_cost: f64,
    quality: u4,
    split: *Split,
) error{OutOfMemory}!void {
    const length = data.len;
    var num_histograms = length / symbols_per_histogram + 1;
    if (num_histograms > max_histograms) num_histograms = max_histograms;
    if (length == 0) {
        split.* = .{ .num_types = 1 };
        return;
    }
    if (length < min_length_for_block_splitting) {
        const types = try allocOrEmpty(u8, allocator, 1);
        errdefer freeOrEmpty(u8, allocator, types);
        const lengths = try allocOrEmpty(u32, allocator, 1);
        errdefer freeOrEmpty(u32, allocator, lengths);
        types[0] = 0;
        lengths[0] = @intCast(length);
        split.* = .{ .types = types, .lengths = lengths, .num_blocks = 1, .num_types = 1 };
        return;
    }
    const histograms = try allocOrEmpty(H, allocator, num_histograms + 1);
    defer freeOrEmpty(H, allocator, histograms);
    const tmp = &histograms[num_histograms];
    const initial_num_histograms = num_histograms;
    initialEntropyCodes(
        H,
        D,
        data,
        length,
        sampling_stride_length,
        num_histograms,
        histograms[0..num_histograms],
    );
    refineEntropyCodes(
        H,
        D,
        data,
        length,
        sampling_stride_length,
        num_histograms,
        histograms[0..num_histograms],
        tmp,
    );
    const block_ids = try allocOrEmpty(u8, allocator, length);
    defer freeOrEmpty(u8, allocator, block_ids);
    const bitmaplen = (num_histograms + 7) >> 3;
    const insert_cost = try allocOrEmpty(f64, allocator, H.size * initial_num_histograms);
    defer freeOrEmpty(f64, allocator, insert_cost);
    const cost = try allocOrEmpty(f64, allocator, initial_num_histograms);
    defer freeOrEmpty(f64, allocator, cost);
    const switch_signal = try allocOrEmpty(u8, allocator, length * bitmaplen);
    defer freeOrEmpty(u8, allocator, switch_signal);
    const new_id = try allocOrEmpty(u16, allocator, initial_num_histograms);
    defer freeOrEmpty(u16, allocator, new_id);
    const iters: usize = if (quality < 11) 3 else 10;
    var num_blocks: usize = 0;
    var iter: usize = 0;
    while (iter < iters) : (iter += 1) {
        num_blocks = findBlocks(
            H,
            D,
            data,
            length,
            block_switch_cost,
            num_histograms,
            histograms[0..num_histograms],
            insert_cost,
            cost,
            switch_signal,
            block_ids,
        );
        num_histograms = remapBlockIds(block_ids, new_id, num_histograms);
        buildBlockHistograms(H, D, data, block_ids, num_histograms, histograms);
    }
    try clusterBlocks(H, D, allocator, data, length, num_blocks, block_ids, split);
}

// ---------------------------------------------------------------------------
// Context histograms
// ---------------------------------------------------------------------------

const BlockSplitIterator = struct {
    split: *const Split,
    idx: usize = 0,
    type_: usize = 0,
    length: usize,

    fn init(split: *const Split) BlockSplitIterator {
        return .{
            .split = split,
            .length = if (split.lengths.len != 0) split.lengths[0] else 0,
        };
    }

    fn next(self: *BlockSplitIterator) void {
        if (self.length == 0) {
            self.idx += 1;
            self.type_ = self.split.types[self.idx];
            self.length = self.split.lengths[self.idx];
        }
        self.length -= 1;
    }
};

/// The reference's `BrotliBuildHistogramsWithContext`: fill the per-context
/// literal and distance histograms and the per-type command histograms.
fn buildHistogramsWithContext(
    window: Window,
    start_pos: usize,
    prev_byte_in: u8,
    prev_byte2_in: u8,
    mode: context_mod.Mode,
    commands: []const match.Command,
    literal_split: *const Split,
    command_split: *const Split,
    distance_split: *const Split,
    literal_histograms: []HistogramLiteral,
    command_histograms: []HistogramCommand,
    distance_histograms: []HistogramDistance,
) void {
    var pos = start_pos;
    var prev_byte = prev_byte_in;
    var prev_byte2 = prev_byte2_in;
    var literal_it: BlockSplitIterator = .init(literal_split);
    var command_it: BlockSplitIterator = .init(command_split);
    var dist_it: BlockSplitIterator = .init(distance_split);
    for (commands) |cmd| {
        command_it.next();
        histAdd(HistogramCommand, &command_histograms[command_it.type_], cmd.cmd_prefix);
        var remaining = cmd.insert_len;
        while (remaining != 0) : (remaining -= 1) {
            literal_it.next();
            const block_type = literal_it.type_;
            const ctx: usize = @intCast(command_mod.literalContext(mode, prev_byte, prev_byte2));
            const context_ix = (block_type << 6) + ctx;
            const literal = window.get(pos);
            histAdd(HistogramLiteral, &literal_histograms[context_ix], literal);
            prev_byte2 = prev_byte;
            prev_byte = literal;
            pos += 1;
        }
        pos += cmd.copy_len;
        if (cmd.copy_len != 0) {
            prev_byte2 = window.get(pos - 2);
            prev_byte = window.get(pos - 1);
            if (cmd.cmd_prefix >= 128) {
                dist_it.next();
                const dctx: usize = @intCast(match.commandDistanceContext(cmd));
                const context_ix = (dist_it.type_ << 2) + dctx;
                histAdd(
                    HistogramDistance,
                    &distance_histograms[context_ix],
                    cmd.dist_prefix & 0x3FF,
                );
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Distance parameter search
// ---------------------------------------------------------------------------

/// The reference's `ComputeDistanceCost`: the population cost plus extra bits
/// of re-encoding every command's distance under `new_params`, or `false`
/// when a distance is not representable.
fn computeDistanceCost(
    commands: []const match.Command,
    orig_params: params.DistanceParams,
    new_params: params.DistanceParams,
    cost: *f64,
    tmp: *HistogramDistance,
) bool {
    histClear(HistogramDistance, tmp);
    const equal_params = orig_params.distance_postfix_bits == new_params.distance_postfix_bits and
        orig_params.num_direct_distance_codes == new_params.num_direct_distance_codes;
    var extra_bits: f64 = 0;
    for (commands) |cmd| {
        if (cmd.copy_len != 0 and cmd.cmd_prefix >= 128) {
            var dist_prefix: u16 = 0;
            if (equal_params) {
                dist_prefix = cmd.dist_prefix;
            } else {
                const distance = match.restoreDistanceCodeGeneral(
                    cmd,
                    orig_params.num_direct_distance_codes,
                    orig_params.distance_postfix_bits,
                );
                if (distance > new_params.max_distance) return false;
                const encoded = match.prefixEncodeCopyDistanceGeneral(
                    distance,
                    new_params.num_direct_distance_codes,
                    new_params.distance_postfix_bits,
                );
                dist_prefix = encoded.code;
            }
            histAdd(HistogramDistance, tmp, dist_prefix & 0x3FF);
            extra_bits += @as(f64, @floatFromInt(dist_prefix >> 10));
        }
    }
    cost.* = populationCost(HistogramDistance, tmp) + extra_bits;
    return true;
}

/// The reference's `BrotliBuildMetaBlock` distance search: walk NPOSTFIX
/// 0..3 and NDIRECT = msb << NPOSTFIX and keep the cheapest distance coding.
fn searchDistanceParams(
    commands: []const match.Command,
    orig_params: params.DistanceParams,
    tmp: *HistogramDistance,
) params.DistanceParams {
    var ndirect_msb: u32 = 0;
    var check_orig = true;
    var best_dist_cost: f64 = 1e99;
    var best = orig_params;
    var npostfix: u5 = 0;
    while (npostfix <= 3) : (npostfix += 1) {
        while (ndirect_msb < 16) : (ndirect_msb += 1) {
            const ndirect = ndirect_msb << npostfix;
            const new_params = params.initDistanceParams(npostfix, ndirect);
            if (new_params.distance_postfix_bits == orig_params.distance_postfix_bits and
                new_params.num_direct_distance_codes == orig_params.num_direct_distance_codes)
            {
                check_orig = false;
            }
            var dist_cost: f64 = 0;
            const ok = computeDistanceCost(commands, orig_params, new_params, &dist_cost, tmp);
            if (!ok) break;
            if (dist_cost > best_dist_cost) break;
            best_dist_cost = dist_cost;
            best = new_params;
        }
        if (ndirect_msb > 0) ndirect_msb -= 1;
        ndirect_msb /= 2;
    }
    if (check_orig) {
        var dist_cost: f64 = 0;
        _ = computeDistanceCost(commands, orig_params, orig_params, &dist_cost, tmp);
        if (dist_cost < best_dist_cost) best = orig_params;
    }
    return best;
}

/// The reference's `RecomputeDistancePrefixes`.
fn recomputeDistancePrefixes(
    commands: []match.Command,
    orig_params: params.DistanceParams,
    new_params: params.DistanceParams,
) void {
    if (orig_params.distance_postfix_bits == new_params.distance_postfix_bits and
        orig_params.num_direct_distance_codes == new_params.num_direct_distance_codes)
    {
        return;
    }
    for (commands) |*cmd| {
        if (cmd.copy_len != 0 and cmd.cmd_prefix >= 128) {
            const distance = match.restoreDistanceCodeGeneral(
                cmd.*,
                orig_params.num_direct_distance_codes,
                orig_params.distance_postfix_bits,
            );
            const encoded = match.prefixEncodeCopyDistanceGeneral(
                distance,
                new_params.num_direct_distance_codes,
                new_params.distance_postfix_bits,
            );
            cmd.dist_prefix = encoded.code;
            cmd.dist_extra = encoded.extra;
        }
    }
}

// ---------------------------------------------------------------------------
// BrotliBuildMetaBlock
// ---------------------------------------------------------------------------

/// One HQ meta-block's split description, histograms, context maps, and
/// chosen distance parameters. Every slice is owned by the caller's
/// allocator and freed by `deinit`.
// ast-grep-ignore: public-struct-field-default -- internal meta-block result
pub const MetaBlockSplitHq = struct {
    literal_split: Split = .{},
    command_split: Split = .{},
    distance_split: Split = .{},
    /// Allocated `num_types * 64` entries; `[0..literal_histograms_size]`
    /// are the clustered literal trees.
    literal_histograms: []HistogramLiteral = &.{},
    literal_histograms_size: usize = 0,
    command_histograms: []HistogramCommand = &.{},
    command_histograms_size: usize = 0,
    /// Allocated `num_types * 4` entries; `[0..distance_histograms_size]`
    /// are the clustered distance trees.
    distance_histograms: []HistogramDistance = &.{},
    distance_histograms_size: usize = 0,
    literal_context_map: []u32 = &.{},
    distance_context_map: []u32 = &.{},
    dist_params: params.DistanceParams = params.default_distance_params,
    literal_context_mode: u2 = 2,

    pub fn deinit(self: *MetaBlockSplitHq, allocator: Allocator) void {
        self.literal_split.deinit(allocator);
        self.command_split.deinit(allocator);
        self.distance_split.deinit(allocator);
        freeOrEmpty(HistogramLiteral, allocator, self.literal_histograms);
        freeOrEmpty(HistogramCommand, allocator, self.command_histograms);
        freeOrEmpty(HistogramDistance, allocator, self.distance_histograms);
        freeOrEmpty(u32, allocator, self.literal_context_map);
        freeOrEmpty(u32, allocator, self.distance_context_map);
        self.* = undefined;
    }
};

fn countLiterals(commands: []const match.Command) usize {
    var total: usize = 0;
    for (commands) |cmd| total += cmd.insert_len;
    return total;
}

fn copyLiteralsToByteArray(
    window: Window,
    start_pos: usize,
    commands: []const match.Command,
    literals: []u8,
) void {
    var pos: usize = 0;
    var cur = start_pos;
    for (commands) |cmd| {
        var remaining = cmd.insert_len;
        while (remaining != 0) : (remaining -= 1) {
            assert(pos < literals.len);
            literals[pos] = window.get(cur);
            pos += 1;
            cur += 1;
        }
        cur += cmd.copy_len;
    }
    assert(pos == literals.len);
}

fn splitBlock(
    allocator: Allocator,
    window: Window,
    start_pos: usize,
    commands: []const match.Command,
    quality: u4,
    mb: *MetaBlockSplitHq,
) error{OutOfMemory}!void {
    // Literals.
    const literal_count = countLiterals(commands);
    const literals = try allocOrEmpty(u8, allocator, literal_count);
    defer freeOrEmpty(u8, allocator, literals);
    copyLiteralsToByteArray(window, start_pos, commands, literals);
    try splitByteVector(
        HistogramLiteral,
        u8,
        allocator,
        literals,
        symbols_per_literal_histogram,
        max_literal_histograms,
        literal_stride_length,
        literal_block_switch_cost,
        quality,
        &mb.literal_split,
    );
    // Command codes.
    const command_codes = try allocOrEmpty(u16, allocator, commands.len);
    defer freeOrEmpty(u16, allocator, command_codes);
    for (commands, 0..) |cmd, i| command_codes[i] = cmd.cmd_prefix;
    try splitByteVector(
        HistogramCommand,
        u16,
        allocator,
        command_codes,
        symbols_per_command_histogram,
        max_command_histograms,
        command_stride_length,
        command_block_switch_cost,
        quality,
        &mb.command_split,
    );
    // Distance codes (only for commands whose distance element is written).
    const distance_codes = try allocOrEmpty(u16, allocator, commands.len);
    defer freeOrEmpty(u16, allocator, distance_codes);
    var distance_count: usize = 0;
    for (commands) |cmd| {
        if (cmd.copy_len != 0 and cmd.cmd_prefix >= 128) {
            distance_codes[distance_count] = cmd.dist_prefix & 0x3FF;
            distance_count += 1;
        }
    }
    try splitByteVector(
        HistogramDistance,
        u16,
        allocator,
        distance_codes[0..distance_count],
        symbols_per_distance_histogram,
        max_distance_histograms,
        distance_stride_length,
        distance_block_switch_cost,
        quality,
        &mb.distance_split,
    );
}

fn optimizeHqHistograms(num_distance_codes: u32, mb: *MetaBlockSplitHq) void {
    var good_for_rle: [704]u8 = undefined;
    for (0..mb.literal_histograms_size) |i| {
        blocks.optimizeHuffmanCountsForRle(
            256,
            mb.literal_histograms[i].data[0..256],
            &good_for_rle,
        );
    }
    for (0..mb.command_histograms_size) |i| {
        blocks.optimizeHuffmanCountsForRle(
            704,
            mb.command_histograms[i].data[0..704],
            &good_for_rle,
        );
    }
    for (0..mb.distance_histograms_size) |i| {
        blocks.optimizeHuffmanCountsForRle(
            num_distance_codes,
            mb.distance_histograms[i].data[0..num_distance_codes],
            &good_for_rle,
        );
    }
}

/// The reference's `BrotliBuildMetaBlock`: search the distance parameters,
/// split and cluster the literal/command/distance block types, build the
/// per-context histograms, cluster them into literal and distance trees with
/// their context maps, and optimize the histogram counts for RLE. `quality`
/// selects the splitter's residual iteration count (3 at q10, 10 at q11).
/// `commands`' distance prefixes are rewritten in place when the search
/// chose different parameters.
pub fn buildMetaBlock(
    allocator: Allocator,
    window: Window,
    start_pos: usize,
    prev_byte: u8,
    prev_byte2: u8,
    commands: []match.Command,
    literal_context_mode: u2,
    orig_dist: params.DistanceParams,
    quality: u4,
) error{OutOfMemory}!MetaBlockSplitHq {
    var mb: MetaBlockSplitHq = .{};
    errdefer mb.deinit(allocator);

    var tmp_dist: HistogramDistance = undefined;
    const dist_params = searchDistanceParams(commands, orig_dist, &tmp_dist);
    recomputeDistancePrefixes(commands, orig_dist, dist_params);
    mb.dist_params = dist_params;
    mb.literal_context_mode = literal_context_mode;

    try splitBlock(allocator, window, start_pos, commands, quality, &mb);

    const lit_in_size = mb.literal_split.num_types << 6;
    const cmd_size = mb.command_split.num_types;
    const dist_in_size = mb.distance_split.num_types << 2;

    const raw_lit = try allocOrEmpty(HistogramLiteral, allocator, lit_in_size);
    defer freeOrEmpty(HistogramLiteral, allocator, raw_lit);
    clearHistograms(HistogramLiteral, raw_lit);
    const raw_dist = try allocOrEmpty(HistogramDistance, allocator, dist_in_size);
    defer freeOrEmpty(HistogramDistance, allocator, raw_dist);
    clearHistograms(HistogramDistance, raw_dist);

    mb.command_histograms = try allocOrEmpty(HistogramCommand, allocator, cmd_size);
    mb.command_histograms_size = cmd_size;
    clearHistograms(HistogramCommand, mb.command_histograms);

    const mode: context_mod.Mode = if (literal_context_mode == 3) .signed else .utf8;
    buildHistogramsWithContext(
        window,
        start_pos,
        prev_byte,
        prev_byte2,
        mode,
        commands,
        &mb.literal_split,
        &mb.command_split,
        &mb.distance_split,
        raw_lit,
        mb.command_histograms,
        raw_dist,
    );

    // Literal context histograms: `num_types * 64` -> at most 256 trees.
    mb.literal_context_map = try allocOrEmpty(u32, allocator, lit_in_size);
    mb.literal_histograms = try allocOrEmpty(HistogramLiteral, allocator, lit_in_size);
    mb.literal_histograms_size = lit_in_size;
    try clusterHistograms(
        HistogramLiteral,
        allocator,
        raw_lit,
        max_clusters,
        mb.literal_histograms,
        &mb.literal_histograms_size,
        mb.literal_context_map,
    );

    // Distance context histograms: `num_types * 4` -> at most 256 trees.
    mb.distance_context_map = try allocOrEmpty(u32, allocator, dist_in_size);
    mb.distance_histograms = try allocOrEmpty(HistogramDistance, allocator, dist_in_size);
    mb.distance_histograms_size = dist_in_size;
    try clusterHistograms(
        HistogramDistance,
        allocator,
        raw_dist,
        max_clusters,
        mb.distance_histograms,
        &mb.distance_histograms_size,
        mb.distance_context_map,
    );

    optimizeHqHistograms(dist_params.alphabet_size_limit, &mb);
    return mb;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "the histogram population cost follows the reference's small cases" {
    var h: HistogramLiteral = undefined;
    histClear(HistogramLiteral, &h);
    try testing.expectEqual(@as(f64, 12), populationCost(HistogramLiteral, &h));
    histAdd(HistogramLiteral, &h, 'a');
    try testing.expectEqual(@as(f64, 12), populationCost(HistogramLiteral, &h));
    histAdd(HistogramLiteral, &h, 'b');
    try testing.expectEqual(@as(f64, 22), populationCost(HistogramLiteral, &h));
    histAdd(HistogramLiteral, &h, 'c');
    // 28 + 2 * (1+1+1) - 1 = 33.
    try testing.expectEqual(@as(f64, 33), populationCost(HistogramLiteral, &h));
}

test "the splitter's LCG is the reference's 16807 sequence" {
    var seed: u32 = 7;
    try testing.expectEqual(@as(u32, 117649), myRand(&seed));
    try testing.expectEqual(@as(u32, 1_977_326_743), myRand(&seed));
}
