//! The optimal-parse zopfli encoder (RFC 7932 §4, §5, §8): the literal cost
//! model, the float32 shortest-path dynamic program over `H10`'s match
//! candidates, the packed `ZopfliNode` path reconstruction, and the q10 /
//! q11 backward-reference drivers (`BrotliZopfliComputeShortestPath`,
//! `BrotliCreateZopfliBackwardReferences`, and
//! `BrotliCreateHqZopfliBackwardReferences`).
//!
//! Ported from google/brotli v1.2.1 `c/enc/backward_references_hq.c` and
//! `c/enc/literal_cost.c` (`THIRD_PARTY.md`). The float32 cost model keeps
//! the C evaluation order (no fused multiply-add); the cost sums are wire
//! decisions because they choose the command path.
//!
//! Format: docs/specs/rfc7932-brotli.txt. Attribution: THIRD_PARTY.md.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const fastmem = @import("fastmem");

const context = @import("encode_context.zig");
const hasher_mod = @import("encode_hasher.zig");
const BackwardMatch = hasher_mod.BackwardMatch;
const Hasher = hasher_mod.Hasher;
const Window = hasher_mod.Window;
const match = @import("encode_match.zig");
const math = @import("encode_math.zig");
const params = @import("encode_params.zig");

/// The reference's `kInfinity`: `~= 2 ^ 127`.
const k_infinity: f32 = 1.7e38;
/// The reference's `BROTLI_LONG_COPY_QUICK_STEP`.
const long_copy_quick_step: usize = 16384;
/// The reference's `BROTLI_NUM_DISTANCE_SHORT_CODES`.
const num_distance_short_codes: usize = 16;

/// The reference's `kDistanceCacheIndex`.
const distance_cache_index = [16]u8{
    0, 1, 2, 3, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1, 1,
};
/// The reference's `kDistanceCacheOffset`.
const distance_cache_offset = [16]i8{
    0, 0, 0, 0, -1, 1, -2, 2, -3, 3, -1, 1, -2, 2, -3, 3,
};

/// The reference's `ZopfliNode` (16 bytes): the command's produced length
/// and code delta, distance, insert length and short code, and the union of
/// cost / shortcut / path-next.
pub const ZopfliNode = extern struct {
    length: u32,
    distance: u32,
    dcode_insert_length: u32,
    u: extern union {
        cost: f32,
        shortcut: u32,
        next: u32,
    },
};

comptime {
    if (@sizeOf(ZopfliNode) != 16) @compileError("ZopfliNode must be 16 bytes");
}

fn nodeCopyLength(self: *const ZopfliNode) usize {
    return self.length & 0x1FFFFFF;
}

fn nodeLengthCode(self: *const ZopfliNode) usize {
    const modifier: u32 = self.length >> 25;
    return @as(usize, self.length & 0x1FFFFFF) + 9 - modifier;
}

fn nodeCopyDistance(self: *const ZopfliNode) usize {
    return self.distance;
}

fn nodeDistanceCode(self: *const ZopfliNode) usize {
    const short_code: u32 = self.dcode_insert_length >> 27;
    return if (short_code == 0)
        @as(usize, self.distance) + num_distance_short_codes - 1
    else
        @as(usize, short_code - 1);
}

fn nodeCommandLength(self: *const ZopfliNode) usize {
    return @as(usize, self.length & 0x1FFFFFF) + (self.dcode_insert_length & 0x7FFFFFF);
}

/// The reference's `BrotliInitZopfliNodes`.
fn initZopfliNodes(nodes: []ZopfliNode) void {
    for (nodes) |*node| {
        node.* = .{
            .length = 1,
            .distance = 0,
            .dcode_insert_length = 0,
            .u = .{ .cost = k_infinity },
        };
    }
}

/// The reference's `ZopfliNode`s helper predicates.
fn maxZopfliLen(quality: u4) usize {
    return if (quality <= 10) 150 else 325;
}

fn maxZopfliCandidates(quality: u4) usize {
    return if (quality <= 10) 1 else 5;
}

// ---------------------------------------------------------------------------
// Literal cost model (`literal_cost.c`)
// ---------------------------------------------------------------------------

fn utf8Position(last: usize, c: usize, clamp: usize) usize {
    if (c < 128) return 0;
    if (c >= 192) return @min(1, clamp);
    if (last < 0xE0) return 0;
    return @min(2, clamp);
}

fn decideMultiByteStatsLevel(window: Window, pos: usize, len: usize) usize {
    var counts = [3]usize{ 0, 0, 0 };
    var max_utf8: usize = 1;
    var last_c: usize = 0;
    for (0..len) |i| {
        const c: usize = window.get(pos + i);
        counts[utf8Position(last_c, c, 2)] += 1;
        last_c = c;
    }
    if (counts[2] < 500) max_utf8 = 1;
    if (counts[1] + counts[2] < 25) max_utf8 = 0;
    return max_utf8;
}

fn estimateBitCostsForLiteralsUtf8(
    window: Window,
    pos: usize,
    len: usize,
    histogram: *[3 * 256]u32,
    cost: []f32,
) void {
    const max_utf8 = decideMultiByteStatsLevel(window, pos, len);
    const window_half: usize = 495;
    const in_window: usize = if (window_half < len) window_half else len;
    var in_window_utf8 = [3]usize{ 0, 0, 0 };
    fastmem.set(u32, histogram[0..], 0);

    // Bootstrap histograms.
    {
        var last_c: usize = 0;
        var utf8_pos: usize = 0;
        for (0..in_window) |i| {
            const c: usize = window.get(pos + i);
            histogram[256 * utf8_pos + c] += 1;
            in_window_utf8[utf8_pos] += 1;
            utf8_pos = utf8Position(last_c, c, max_utf8);
            last_c = c;
        }
    }
    const prologue_length = 2000;
    const multiplier = 0.35 / 2000.0;
    for (0..len) |i| {
        if (i >= window_half) {
            const c: usize = if (i < window_half + 1)
                0
            else
                window.get(pos + i - window_half - 1);
            const last_c: usize = if (i < window_half + 2)
                0
            else
                window.get(pos + i - window_half - 2);
            const utf8_pos2 = utf8Position(last_c, c, max_utf8);
            const old_c: usize = window.get(pos + i - window_half);
            histogram[256 * utf8_pos2 + old_c] -= 1;
            in_window_utf8[utf8_pos2] -= 1;
        }
        if (i + window_half < len) {
            const c: usize = window.get(pos + i + window_half - 1);
            const last_c: usize = window.get(pos + i + window_half - 2);
            const utf8_pos2 = utf8Position(last_c, c, max_utf8);
            const new_c: usize = window.get(pos + i + window_half);
            histogram[256 * utf8_pos2 + new_c] += 1;
            in_window_utf8[utf8_pos2] += 1;
        }
        const c: usize = if (i < 1) 0 else window.get(pos + i - 1);
        const last_c: usize = if (i < 2) 0 else window.get(pos + i - 2);
        const utf8_pos = utf8Position(last_c, c, max_utf8);
        const current: usize = window.get(pos + i);
        var histo: usize = histogram[256 * utf8_pos + current];
        if (histo == 0) histo = 1;
        var lit_cost: f64 = math.fastLog2(in_window_utf8[utf8_pos]) - math.fastLog2(histo);
        lit_cost += 0.02905;
        if (lit_cost < 1.0) {
            lit_cost *= 0.5;
            lit_cost += 0.5;
        }
        if (i < prologue_length) {
            lit_cost += 0.35 + multiplier * @as(f64, @floatFromInt(i));
        }
        cost[i] = @floatCast(lit_cost);
    }
}

fn estimateBitCostsForLiteralsNonUtf8(
    window: Window,
    pos: usize,
    len: usize,
    histogram: *[3 * 256]u32,
    cost: []f32,
) void {
    const window_half: usize = 2000;
    var in_window: usize = if (window_half < len) window_half else len;
    fastmem.set(u32, histogram[0..256], 0);
    for (0..in_window) |i| {
        histogram[window.get(pos + i)] += 1;
    }
    for (0..len) |i| {
        if (i >= window_half) {
            histogram[window.get(pos + i - window_half)] -= 1;
            in_window -= 1;
        }
        if (i + window_half < len) {
            histogram[window.get(pos + i + window_half)] += 1;
            in_window += 1;
        }
        const current: usize = window.get(pos + i);
        var histo: usize = histogram[current];
        if (histo == 0) histo = 1;
        var lit_cost: f64 = math.fastLog2(in_window) - math.fastLog2(histo);
        lit_cost += 0.029;
        if (lit_cost < 1.0) {
            lit_cost *= 0.5;
            lit_cost += 0.5;
        }
        cost[i] = @floatCast(lit_cost);
    }
}

/// The reference's `BrotliEstimateBitCostsForLiterals`: fill `cost[0..len]`
/// with the per-byte literal bit costs.
fn estimateBitCostsForLiterals(
    window: Window,
    pos: usize,
    len: usize,
    histogram: *[3 * 256]u32,
    cost: []f32,
) void {
    if (context.isMostlyUtf8(window, pos, len, context.min_utf8_ratio)) {
        estimateBitCostsForLiteralsUtf8(window, pos, len, histogram, cost);
    } else {
        estimateBitCostsForLiteralsNonUtf8(window, pos, len, histogram, cost);
    }
}

// ---------------------------------------------------------------------------
// The float32 cost model
// ---------------------------------------------------------------------------

const ZopfliCostModel = struct {
    cost_cmd: [704]f32 = undefined,
    cost_dist: [544]f32 = undefined,
    distance_histogram_size: usize = 0,
    literal_costs: []f32 = &.{},
    literal_histograms: [3 * 256]u32 = undefined,
    min_cost_cmd: f32 = 0,
    num_bytes: usize = 0,

    fn literalCosts(self: *const ZopfliCostModel, from: usize, to: usize) f32 {
        return self.literal_costs[to] - self.literal_costs[from];
    }
};

/// The reference's `SetCost`: the Shannon cost of each symbol, with a 1-bit
/// floor and a missing-symbol cost.
fn setCost(histogram: []const u32, literal_histogram: bool, cost: []f32) void {
    var sum: usize = 0;
    for (histogram) |value| sum += value;
    const log2sum: f32 = @floatCast(math.fastLog2(sum));
    var missing_symbol_sum = sum;
    if (!literal_histogram) {
        for (histogram) |value| {
            if (value == 0) missing_symbol_sum += 1;
        }
    }
    const missing_symbol_cost: f32 =
        @as(f32, @floatCast(math.fastLog2(missing_symbol_sum))) + 2;
    for (histogram, 0..) |value, i| {
        if (value == 0) {
            cost[i] = missing_symbol_cost;
            continue;
        }
        var symbol_cost: f32 = log2sum - @as(f32, @floatCast(math.fastLog2(value)));
        if (symbol_cost < 1) symbol_cost = 1;
        cost[i] = symbol_cost;
    }
}

/// The reference's `ZopfliCostModelSetFromCommands`: build the cost tables
/// and cumulative literal costs from a pass's command histogram.
fn setModelFromCommands(
    model: *ZopfliCostModel,
    position: usize,
    window: Window,
    commands: []const match.Command,
    last_insert_len: usize,
) void {
    var histogram_literal: [256]u32 = @splat(0);
    var histogram_cmd: [704]u32 = @splat(0);
    var histogram_dist: [544]u32 = @splat(0);
    var cost_literal: [256]f32 = undefined;
    var pos = position - last_insert_len;
    for (commands) |cmd| {
        const inslength: usize = cmd.insert_len;
        const copylength: usize = cmd.copy_len;
        const distcode: usize = cmd.dist_prefix & 0x3FF;
        const cmdcode: usize = cmd.cmd_prefix;
        histogram_cmd[cmdcode] += 1;
        if (cmdcode >= 128) histogram_dist[distcode] += 1;
        for (0..inslength) |j| {
            histogram_literal[window.get(pos + j)] += 1;
        }
        pos += inslength + copylength;
    }
    setCost(histogram_literal[0..], true, cost_literal[0..]);
    setCost(histogram_cmd[0..], false, model.cost_cmd[0..]);
    setCost(
        histogram_dist[0..model.distance_histogram_size],
        false,
        model.cost_dist[0..model.distance_histogram_size],
    );
    var min_cost_cmd: f32 = k_infinity;
    for (0..704) |i| min_cost_cmd = @min(min_cost_cmd, model.cost_cmd[i]);
    model.min_cost_cmd = min_cost_cmd;
    const literal_costs = model.literal_costs;
    var literal_carry: f32 = 0.0;
    literal_costs[0] = 0.0;
    for (0..model.num_bytes) |i| {
        literal_carry += cost_literal[window.get(position + i)];
        literal_costs[i + 1] = literal_costs[i] + literal_carry;
        literal_carry -= literal_costs[i + 1] - literal_costs[i];
    }
}

/// The reference's `ZopfliCostModelSetFromLiteralCosts`.
fn setModelFromLiteralCosts(model: *ZopfliCostModel, position: usize, window: Window) void {
    const literal_costs = model.literal_costs;
    var literal_carry: f32 = 0.0;
    estimateBitCostsForLiterals(
        window,
        position,
        model.num_bytes,
        &model.literal_histograms,
        literal_costs[1..],
    );
    literal_costs[0] = 0.0;
    for (0..model.num_bytes) |i| {
        literal_carry += literal_costs[i + 1];
        literal_costs[i + 1] = literal_costs[i] + literal_carry;
        literal_carry -= literal_costs[i + 1] - literal_costs[i];
    }
    for (0..704) |i| model.cost_cmd[i] = @floatCast(math.fastLog2(11 + i));
    for (0..model.distance_histogram_size) |i| {
        model.cost_dist[i] = @floatCast(math.fastLog2(20 + i));
    }
    model.min_cost_cmd = @floatCast(math.fastLog2(11));
}

// ---------------------------------------------------------------------------
// The shortest-path DP
// ---------------------------------------------------------------------------

const PosData = struct {
    pos: usize,
    distance_cache: [4]i32,
    costdiff: f32,
    cost: f32,
};

const StartPosQueue = struct {
    q: [8]PosData = undefined,
    idx: usize = 0,

    fn size(self: *const StartPosQueue) usize {
        return @min(self.idx, 8);
    }

    fn push(self: *StartPosQueue, posdata: PosData) void {
        const old_idx = self.idx;
        self.idx += 1;
        var offset: usize = (~old_idx) & 7;
        const len = self.size();
        self.q[offset] = posdata;
        for (1..len) |_| {
            if (self.q[offset & 7].costdiff > self.q[(offset + 1) & 7].costdiff) {
                const tmp = self.q[offset & 7];
                self.q[offset & 7] = self.q[(offset + 1) & 7];
                self.q[(offset + 1) & 7] = tmp;
            }
            offset += 1;
        }
    }

    fn at(self: *const StartPosQueue, k: usize) *const PosData {
        return &self.q[(k -% self.idx) & 7];
    }
};

/// The reference's `UpdateZopfliNode`.
fn updateZopfliNode(
    nodes: []ZopfliNode,
    pos: usize,
    start_pos: usize,
    len: usize,
    len_code: usize,
    dist: usize,
    short_code: usize,
    cost: f32,
) void {
    const next = &nodes[pos + len];
    const modifier: u32 = @intCast(len + 9 - len_code);
    next.length = @as(u32, @intCast(len)) | (modifier << 25);
    next.distance = @truncate(dist);
    next.dcode_insert_length = @intCast((short_code << 27) | (pos - start_pos));
    next.u.cost = cost;
}

/// The reference's `ComputeMinimumCopyLength`.
fn computeMinimumCopyLength(
    start_cost: f32,
    nodes: []const ZopfliNode,
    num_bytes: usize,
    pos: usize,
) usize {
    var min_cost = start_cost;
    var len: usize = 2;
    var next_len_bucket: usize = 4;
    var next_len_offset: usize = 10;
    while (pos + len <= num_bytes and nodes[pos + len].u.cost <= min_cost) {
        len += 1;
        if (len == next_len_offset) {
            min_cost += 1.0;
            next_len_offset += next_len_bucket;
            next_len_bucket *= 2;
        }
    }
    return len;
}

/// The reference's `ComputeDistanceShortcut`.
fn computeDistanceShortcut(
    block_start: usize,
    pos: usize,
    max_backward_limit: usize,
    gap: usize,
    nodes: []const ZopfliNode,
) u32 {
    const c_len = nodeCopyLength(&nodes[pos]);
    const i_len: usize = nodes[pos].dcode_insert_length & 0x7FFFFFF;
    const dist = nodeCopyDistance(&nodes[pos]);
    if (pos == 0) return 0;
    if (dist + c_len <= block_start + pos + gap and
        dist <= max_backward_limit + gap and
        nodeDistanceCode(&nodes[pos]) > 0)
    {
        return @intCast(pos);
    }
    return nodes[pos - c_len - i_len].u.shortcut;
}

/// The reference's `ComputeDistanceCache`: the last four distances along
/// the shortest path, falling back to the starting cache from its start.
fn computeDistanceCache(
    pos: usize,
    starting_dist_cache: *const [16]i32,
    nodes: []const ZopfliNode,
    dist_cache: *[4]i32,
) void {
    var idx: usize = 0;
    var p: usize = nodes[pos].u.shortcut;
    while (idx < 4 and p > 0) {
        const i_len: usize = nodes[p].dcode_insert_length & 0x7FFFFFF;
        const c_len = nodeCopyLength(&nodes[p]);
        const dist = nodeCopyDistance(&nodes[p]);
        dist_cache[idx] = @intCast(dist);
        idx += 1;
        p = nodes[p - c_len - i_len].u.shortcut;
    }
    var src: usize = 0;
    while (idx < 4) : ({
        idx += 1;
        src += 1;
    }) {
        dist_cache[idx] = starting_dist_cache[src];
    }
}

/// The reference's `EvaluateNode`: materialize the node's shortcut and push
/// it onto the start-position queue when it is eligible.
fn evaluateNode(
    block_start: usize,
    pos: usize,
    max_backward_limit: usize,
    gap: usize,
    starting_dist_cache: *const [16]i32,
    model: *const ZopfliCostModel,
    queue: *StartPosQueue,
    nodes: []ZopfliNode,
) void {
    const node_cost = nodes[pos].u.cost;
    nodes[pos].u.shortcut = computeDistanceShortcut(
        block_start,
        pos,
        max_backward_limit,
        gap,
        nodes,
    );
    if (node_cost <= model.literalCosts(0, pos)) {
        var posdata: PosData = .{
            .pos = pos,
            .distance_cache = undefined,
            .costdiff = node_cost - model.literalCosts(0, pos),
            .cost = node_cost,
        };
        computeDistanceCache(pos, starting_dist_cache, nodes, &posdata.distance_cache);
        queue.push(posdata);
    }
}

/// The reference's `UpdateNodes`: for one position, try the 16
/// last-distance candidates and the `H10` match list, updating the shortest
/// path. Returns the longest copy length considered (`result`).
fn updateNodes(
    num_bytes: usize,
    block_start: usize,
    pos: usize,
    window: Window,
    quality: u4,
    max_backward_limit: usize,
    starting_dist_cache: *const [16]i32,
    num_matches: usize,
    matches: []const BackwardMatch,
    model: *const ZopfliCostModel,
    queue: *StartPosQueue,
    nodes: []ZopfliNode,
) usize {
    const gap: usize = 0;
    const cur_ix = block_start + pos;
    const max_distance = @min(cur_ix, max_backward_limit);
    const dictionary_start = @min(cur_ix, max_backward_limit);
    const max_len = num_bytes - pos;
    const max_zopfli_len = maxZopfliLen(quality);
    const max_iters = maxZopfliCandidates(quality);
    var result: usize = 0;

    evaluateNode(
        block_start,
        pos,
        max_backward_limit,
        gap,
        starting_dist_cache,
        model,
        queue,
        nodes,
    );
    var min_len: usize = undefined;
    {
        const posdata = queue.at(0);
        const min_cost = posdata.cost + model.min_cost_cmd +
            model.literalCosts(posdata.pos, pos);
        min_len = computeMinimumCopyLength(min_cost, nodes, num_bytes, pos);
    }
    var k: usize = 0;
    while (k < max_iters and k < queue.size()) : (k += 1) {
        const posdata = queue.at(k);
        const start = posdata.pos;
        const inscode = match.insertLengthCode(pos - start);
        const start_costdiff = posdata.costdiff;
        const base_cost: f32 = start_costdiff +
            @as(f32, @floatFromInt(match.insert_extra[inscode])) +
            model.literalCosts(0, pos);

        // Last-distance candidates.
        var best_len = min_len - 1;
        var j: usize = 0;
        while (j < 16 and best_len < max_len) : (j += 1) {
            const idx = distance_cache_index[j];
            const backward_i: i32 = posdata.distance_cache[idx] +
                distance_cache_offset[j];
            const backward: usize = @bitCast(@as(isize, backward_i));
            var len: usize = 0;
            if ((cur_ix & window.mask) + best_len > window.mask) break;
            if (backward > dictionary_start + gap) continue;
            if (backward <= max_distance) {
                if (cur_ix -% backward >= cur_ix) continue;
                const prev_ix = cur_ix - backward;
                const prev_masked = prev_ix & window.mask;
                const continuation = window.get(cur_ix + best_len);
                if (prev_masked + best_len > window.mask or
                    continuation != window.get(prev_ix + best_len)) continue;
                len = hasher_mod.findMatchLength(window, prev_ix, cur_ix, max_len);
            } else {
                continue;
            }
            const dist_cost: f32 = base_cost + model.cost_dist[j];
            var l = best_len + 1;
            while (l <= len) : (l += 1) {
                const copycode = match.copyLengthCode(l);
                const cmdcode = match.combineLengthCodes(inscode, copycode, j == 0);
                const cost: f32 = (if (cmdcode < 128) base_cost else dist_cost) +
                    @as(f32, @floatFromInt(match.copy_extra[copycode])) +
                    model.cost_cmd[cmdcode];
                if (cost < nodes[pos + l].u.cost) {
                    updateZopfliNode(nodes, pos, start, l, l, backward, j + 1, cost);
                    if (l > result) result = l;
                }
                best_len = l;
            }
        }
        if (k >= 2) continue;

        // All window and dictionary matches.
        var len = min_len;
        for (0..num_matches) |mi| {
            const m = matches[mi];
            const dist: usize = m.distance;
            const is_dictionary_match = dist > dictionary_start + gap;
            const dist_code = dist + num_distance_short_codes - 1;
            const encoded = match.prefixEncodeCopyDistanceGeneral(dist_code, 0, 0);
            const dist_symbol = encoded.code;
            const distnumextra: u32 = dist_symbol >> 10;
            const dist_cost: f32 = base_cost +
                @as(f32, @floatFromInt(distnumextra)) +
                model.cost_dist[dist_symbol & 0x3FF];
            const max_match_len = m.length();
            if (len < max_match_len and
                (is_dictionary_match or max_match_len > max_zopfli_len))
            {
                len = max_match_len;
            }
            while (len <= max_match_len) : (len += 1) {
                const len_code = if (is_dictionary_match) m.lengthCode() else len;
                const copycode = match.copyLengthCode(len_code);
                const cmdcode = match.combineLengthCodes(inscode, copycode, false);
                const cost: f32 = dist_cost +
                    @as(f32, @floatFromInt(match.copy_extra[copycode])) +
                    model.cost_cmd[cmdcode];
                if (cost < nodes[pos + len].u.cost) {
                    updateZopfliNode(
                        nodes,
                        pos,
                        start,
                        len,
                        len_code,
                        dist,
                        0,
                        cost,
                    );
                    if (len > result) result = len;
                }
            }
        }
    }
    return result;
}

/// The reference's `ComputeShortestPathFromNodes`: trace the path back from
/// `nodes[num_bytes]` and return its command count.
fn computeShortestPathFromNodes(num_bytes: usize, nodes: []ZopfliNode) usize {
    var index = num_bytes;
    var num_commands: usize = 0;
    while ((nodes[index].dcode_insert_length & 0x7FFFFFF) == 0 and
        nodes[index].length == 1) : (index -= 1)
    {}
    nodes[index].u.next = std.math.maxInt(u32);
    while (index != 0) {
        const len = nodeCommandLength(&nodes[index]);
        index -= len;
        nodes[index].u.next = @intCast(len);
        num_commands += 1;
    }
    return num_commands;
}

/// The reference's `BrotliZopfliCreateCommands`: emit the command list from
/// the shortest path and update the distance ring.
fn createCommands(
    num_bytes: usize,
    block_start: usize,
    nodes: []const ZopfliNode,
    dist_cache: *[16]i32,
    last_insert_len: *usize,
    lgwin: u6,
    commands: []match.Command,
    num_literals: *usize,
) void {
    const max_backward_limit = (@as(usize, 1) << @intCast(lgwin)) - 16;
    var pos: usize = 0;
    var offset: u32 = nodes[0].u.next;
    var i: usize = 0;
    while (offset != std.math.maxInt(u32)) : (i += 1) {
        assert(i < commands.len);
        const next = &nodes[pos + offset];
        const copy_length = nodeCopyLength(next);
        var insert_length: usize = next.dcode_insert_length & 0x7FFFFFF;
        pos += insert_length;
        offset = next.u.next;
        if (i == 0) {
            insert_length += last_insert_len.*;
            last_insert_len.* = 0;
        }
        {
            const distance = nodeCopyDistance(next);
            const len_code = nodeLengthCode(next);
            const dictionary_start = @min(block_start + pos, max_backward_limit);
            const is_dictionary = distance > dictionary_start;
            const dist_code = nodeDistanceCode(next);
            const delta: i32 = @as(i32, @intCast(len_code)) -
                @as(i32, @intCast(copy_length));
            match.initCommandGeneral(
                insert_length,
                copy_length,
                delta,
                dist_code,
                0,
                0,
                &commands[i],
            );
            if (!is_dictionary and dist_code > 0) {
                dist_cache[3] = dist_cache[2];
                dist_cache[2] = dist_cache[1];
                dist_cache[1] = dist_cache[0];
                dist_cache[0] = @intCast(distance);
            }
        }
        num_literals.* += insert_length;
        pos += copy_length;
    }
    last_insert_len.* += num_bytes - pos;
}

// ---------------------------------------------------------------------------
// The q10 driver
// ---------------------------------------------------------------------------

fn initModel(
    model: *ZopfliCostModel,
    distance_histogram_size: usize,
    literal_costs: []f32,
    num_bytes: usize,
) void {
    model.* = .{
        .distance_histogram_size = @min(distance_histogram_size, 544),
        .literal_costs = literal_costs,
        .num_bytes = num_bytes,
    };
}

/// The reference's `BrotliZopfliComputeShortestPath`: run `H10` and the DP
/// over one input block. Returns the command count.
pub fn computeShortestPath(
    allocator: Allocator,
    num_bytes: usize,
    position: usize,
    window: Window,
    quality: u4,
    lgwin: u6,
    dist_cache: *[16]i32,
    hasher: *Hasher,
    nodes: []ZopfliNode,
) error{OutOfMemory}!usize {
    assert(nodes.len >= num_bytes + 1);
    const max_backward_limit = (@as(usize, 1) << @intCast(lgwin)) - 16;
    const max_zopfli_len = maxZopfliLen(quality);
    const literal_costs = try allocOrEmpty(f32, allocator, num_bytes + 2);
    defer freeOrEmpty(f32, allocator, literal_costs);
    var model: ZopfliCostModel = undefined;
    initModel(&model, params.default_distance_params.alphabet_size_limit, literal_costs, num_bytes);
    var queue: StartPosQueue = .{};
    nodes[0].length = 0;
    nodes[0].u.cost = 0;
    setModelFromLiteralCosts(&model, position, window);
    const store_end = if (num_bytes >= 128) position + num_bytes - 128 + 1 else position;
    var matches_buf: [128]BackwardMatch = undefined;
    var i: usize = 0;
    while (i + 3 < num_bytes) : (i += 1) {
        const pos = position + i;
        const max_distance = @min(pos, max_backward_limit);
        const dictionary_start = @min(pos, max_backward_limit);
        var num_matches = hasher.findAllMatches(
            window,
            pos,
            num_bytes - i,
            max_distance,
            dictionary_start,
            params.default_distance_params.max_distance,
            quality,
            matches_buf[0..],
        );
        if (num_matches > 0 and matches_buf[num_matches - 1].length() > max_zopfli_len) {
            matches_buf[0] = matches_buf[num_matches - 1];
            num_matches = 1;
        }
        var skip = updateNodes(
            num_bytes,
            position,
            i,
            window,
            quality,
            max_backward_limit,
            dist_cache,
            num_matches,
            matches_buf[0..num_matches],
            &model,
            &queue,
            nodes,
        );
        if (skip < long_copy_quick_step) skip = 0;
        if (num_matches == 1 and matches_buf[0].length() > max_zopfli_len) {
            skip = @max(matches_buf[0].length(), skip);
        }
        if (skip > 1) {
            hasher.storeRange(window, pos + 1, @min(pos + skip, store_end));
            skip -= 1;
            while (skip != 0) {
                i += 1;
                if (i + 3 >= num_bytes) break;
                evaluateNode(
                    position,
                    i,
                    max_backward_limit,
                    0,
                    dist_cache,
                    &model,
                    &queue,
                    nodes,
                );
                skip -= 1;
            }
        }
    }
    return computeShortestPathFromNodes(num_bytes, nodes);
}

/// The reference's `BrotliCreateZopfliBackwardReferences` (q10): allocate
/// the nodes, run the shortest path, and emit the commands. Returns the
/// command count appended to `commands_out`.
pub fn createZopfliBackwardReferences(
    allocator: Allocator,
    num_bytes: usize,
    position: usize,
    window: Window,
    quality: u4,
    lgwin: u6,
    dist_cache: *[16]i32,
    hasher: *Hasher,
    commands_out: []match.Command,
    last_insert_len: *usize,
    num_literals: *usize,
) error{OutOfMemory}!usize {
    const nodes = try allocOrEmpty(ZopfliNode, allocator, num_bytes + 1);
    defer freeOrEmpty(ZopfliNode, allocator, nodes);
    initZopfliNodes(nodes);
    const num_commands = try computeShortestPath(
        allocator,
        num_bytes,
        position,
        window,
        quality,
        lgwin,
        dist_cache,
        hasher,
        nodes,
    );
    createCommands(
        num_bytes,
        position,
        nodes,
        dist_cache,
        last_insert_len,
        lgwin,
        commands_out,
        num_literals,
    );
    return num_commands;
}

// ---------------------------------------------------------------------------
// The q11 driver
// ---------------------------------------------------------------------------

/// The reference's `ZopfliIterate`: run the DP over precollected matches.
fn zopfliIterate(
    num_bytes: usize,
    position: usize,
    window: Window,
    quality: u4,
    lgwin: u6,
    dist_cache: *const [16]i32,
    model: *const ZopfliCostModel,
    num_matches: []const u32,
    matches: []const BackwardMatch,
    nodes: []ZopfliNode,
) usize {
    const max_backward_limit = (@as(usize, 1) << @intCast(lgwin)) - 16;
    const max_zopfli_len = maxZopfliLen(quality);
    var queue: StartPosQueue = .{};
    var cur_match_pos: usize = 0;
    nodes[0].length = 0;
    nodes[0].u.cost = 0;
    var i: usize = 0;
    while (i + 3 < num_bytes) : (i += 1) {
        var skip = updateNodes(
            num_bytes,
            position,
            i,
            window,
            quality,
            max_backward_limit,
            dist_cache,
            num_matches[i],
            matches[cur_match_pos..],
            model,
            &queue,
            nodes,
        );
        if (skip < long_copy_quick_step) skip = 0;
        cur_match_pos += num_matches[i];
        if (num_matches[i] == 1 and
            matches[cur_match_pos - 1].length() > max_zopfli_len)
        {
            skip = @max(matches[cur_match_pos - 1].length(), skip);
        }
        if (skip > 1) {
            skip -= 1;
            while (skip != 0) {
                i += 1;
                if (i + 3 >= num_bytes) break;
                evaluateNode(
                    position,
                    i,
                    max_backward_limit,
                    0,
                    dist_cache,
                    model,
                    &queue,
                    nodes,
                );
                cur_match_pos += num_matches[i];
                skip -= 1;
            }
        }
    }
    return computeShortestPathFromNodes(num_bytes, nodes);
}

/// The reference's `BrotliCreateHqZopfliBackwardReferences` (q11): collect
/// every position's matches once, then run the DP twice (literal costs, then
/// the command-histogram model).
pub fn createHqZopfliBackwardReferences(
    allocator: Allocator,
    num_bytes: usize,
    position: usize,
    window: Window,
    quality: u4,
    lgwin: u6,
    dist_cache: *[16]i32,
    hasher: *Hasher,
    commands_out: []match.Command,
    last_insert_len: *usize,
    num_literals: *usize,
) error{OutOfMemory}!usize {
    const max_backward_limit = (@as(usize, 1) << @intCast(lgwin)) - 16;
    const store_end = if (num_bytes >= 128) position + num_bytes - 128 + 1 else position;
    const num_matches = try allocOrEmpty(u32, allocator, num_bytes);
    defer freeOrEmpty(u32, allocator, num_matches);
    fastmem.set(u32, num_matches, 0);
    var matches_cap = 4 * num_bytes;
    if (matches_cap < 128) matches_cap = 128;
    var matches = try allocOrEmpty(BackwardMatch, allocator, matches_cap);
    defer freeOrEmpty(BackwardMatch, allocator, matches);
    var cur_match_pos: usize = 0;
    var matches_buf: [128]BackwardMatch = undefined;
    var i: usize = 0;
    while (i + 3 < num_bytes) : (i += 1) {
        const pos = position + i;
        const max_distance = @min(pos, max_backward_limit);
        const dictionary_start = @min(pos, max_backward_limit);
        const max_length = num_bytes - i;
        // Ensure enough free slots for one position's matches.
        if (matches_cap < cur_match_pos + 128) {
            var new_cap = matches_cap;
            while (new_cap < cur_match_pos + 128) new_cap *= 2;
            const new_matches = try allocOrEmpty(BackwardMatch, allocator, new_cap);
            if (cur_match_pos != 0) {
                fastmem.copy(
                    BackwardMatch,
                    new_matches[0..cur_match_pos],
                    matches[0..cur_match_pos],
                );
            }
            freeOrEmpty(BackwardMatch, allocator, matches);
            matches = new_matches;
            matches_cap = new_cap;
        }
        const num_found = hasher.findAllMatches(
            window,
            pos,
            max_length,
            max_distance,
            dictionary_start,
            params.default_distance_params.max_distance,
            quality,
            matches_buf[0..],
        );
        assert(num_found <= 128);
        if (num_found != 0) {
            for (0..num_found) |k| matches[cur_match_pos + k] = matches_buf[k];
        }
        const cur_match_end = cur_match_pos + num_found;
        num_matches[i] = @intCast(num_found);
        if (num_found > 0) {
            const match_len = matches[cur_match_end - 1].length();
            if (match_len > 325) {
                const skip = match_len - 1;
                matches[cur_match_pos] = matches[cur_match_end - 1];
                cur_match_pos += 1;
                num_matches[i] = 1;
                hasher.storeRange(window, pos + 1, @min(pos + match_len, store_end));
                fastmem.set(u32, num_matches[i + 1 ..][0..skip], 0);
                i += skip;
            } else {
                cur_match_pos = cur_match_end;
            }
        }
    }
    const orig_num_literals = num_literals.*;
    const orig_last_insert_len = last_insert_len.*;
    const orig_dist_cache: [4]i32 = dist_cache[0..4].*;
    const nodes = try allocOrEmpty(ZopfliNode, allocator, num_bytes + 1);
    defer freeOrEmpty(ZopfliNode, allocator, nodes);
    const literal_costs = try allocOrEmpty(f32, allocator, num_bytes + 2);
    defer freeOrEmpty(f32, allocator, literal_costs);
    var model: ZopfliCostModel = undefined;
    initModel(
        &model,
        params.default_distance_params.alphabet_size_limit,
        literal_costs,
        num_bytes,
    );
    var prev_commands_len: usize = 0;
    var pass: usize = 0;
    while (pass < 2) : (pass += 1) {
        initZopfliNodes(nodes);
        if (pass == 0) {
            setModelFromLiteralCosts(&model, position, window);
        } else {
            setModelFromCommands(
                &model,
                position,
                window,
                commands_out[0..prev_commands_len],
                orig_last_insert_len,
            );
        }
        num_literals.* = orig_num_literals;
        last_insert_len.* = orig_last_insert_len;
        dist_cache[0..4].* = orig_dist_cache;
        const count = zopfliIterate(
            num_bytes,
            position,
            window,
            quality,
            lgwin,
            dist_cache,
            &model,
            num_matches[0..num_bytes],
            matches[0..cur_match_pos],
            nodes,
        );
        createCommands(
            num_bytes,
            position,
            nodes,
            dist_cache,
            last_insert_len,
            lgwin,
            commands_out,
            num_literals,
        );
        prev_commands_len = count;
    }
    return prev_commands_len;
}

fn allocOrEmpty(comptime T: type, allocator: Allocator, n: usize) error{OutOfMemory}![]T {
    if (n == 0) return &.{};
    return allocator.alloc(T, n);
}

fn freeOrEmpty(comptime T: type, allocator: Allocator, slice: []T) void {
    if (slice.len != 0) allocator.free(slice);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "the zopfli node packs length, delta, distance, and short code" {
    var nodes: [6]ZopfliNode = undefined;
    initZopfliNodes(&nodes);
    try testing.expectEqual(@as(usize, 1), @as(usize, nodes[0].length));
    updateZopfliNode(&nodes, 0, 0, 5, 7, 100, 0, 3.5);
    const n = &nodes[5];
    try testing.expectEqual(@as(usize, 5), nodeCopyLength(n));
    try testing.expectEqual(@as(usize, 7), nodeLengthCode(n));
    try testing.expectEqual(@as(usize, 100), nodeCopyDistance(n));
    try testing.expectEqual(@as(usize, 115), nodeDistanceCode(n));
    try testing.expectEqual(@as(usize, 5), nodeCommandLength(n));
}

test "setCost follows the reference's floor and missing-symbol cost" {
    const histo = [_]u32{ 0, 3, 1, 0 };
    var cost: [4]f32 = undefined;
    setCost(&histo, false, &cost);
    // sum = 4, missing_symbol_sum = 6, log2(4) = 2, log2(6) + 2.
    try testing.expectApproxEqAbs(@as(f32, @floatCast(math.fastLog2(6) + 2)), cost[0], 1e-6);
    // The 3-count symbol is above the 1-bit floor; the 1-count symbol hits it.
    try testing.expectApproxEqAbs(@as(f32, 1), cost[1], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 2), cost[2], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, @floatCast(math.fastLog2(6) + 2)), cost[3], 1e-6);
}
