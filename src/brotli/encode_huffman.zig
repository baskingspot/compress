//! The encoder's prefix-code construction (RFC 7932 §3.2, §3.4, §3.5): the
//! depth-limited Huffman builder (the reference's two-queue merge over a
//! sorted leaf array, with the count-limit retry that guarantees the depth
//! limit), §3.2's canonical assignment, and §3.5's run-length serialization
//! of a depth sequence. The wire form itself is written by `encode.zig`,
//! which owns the bit writer.
//!
//! Ported from google/brotli v1.2.0 `c/enc/entropy_encode.c` (`THIRD_PARTY.md`).
//! Format: docs/specs/rfc7932-brotli.txt.

const std = @import("std");
const assert = std.debug.assert;

const fastmem = @import("fastmem");

const bits_mod = @import("encode_bits.zig");
const BitWriter = bits_mod.BitWriter;
const EmitError = bits_mod.EmitError;
const static_tables = @import("encode_static_data.zig");

/// One node of the builder's merge: a leaf carries its symbol in `value`
/// (`left < 0`), an internal node carries its children's pool indices.
/// The reference's `HuffmanTree`.
pub const Node = struct {
    count: u32,
    left: i16,
    value: i16,
};

/// The reference's sentinel: a count above any real one, so a parent always
/// wins the merge against it.
const sentinel: Node = .{ .count = std.math.maxInt(u32), .left = -1, .value = -1 };

/// The reference's `kBrotliShellGaps`, used by the Shell sort for n >= 57.
const shell_gaps = [6]usize{ 132, 57, 23, 10, 4, 1 };

/// §3.2's ordering rule, the reference's comparator: by count ascending, ties
/// by symbol index *descending*. The tie-break is a wire detail, not a
/// convention — the depths it produces decide every tree's shape.
fn lessThan(a: Node, b: Node) bool {
    if (a.count != b.count) return a.count < b.count;
    return a.value > b.value;
}

/// The fast builder's comparator: count only, no symbol tie-break
/// (`SortHuffmanTree` in `brotli_bit_stream.c`).
fn lessFast(a: Node, b: Node) bool {
    return a.count < b.count;
}

/// The reference's `SortHuffmanTreeItems`: insertion sort below 13 items,
/// Shell sort over the fixed gaps above. Ported as written — a different
/// sort with the same comparator can produce a different tree.
fn sortItems(items: []Node, comptime less: fn (Node, Node) bool) void {
    const n = items.len;
    if (n < 13) {
        var i: usize = 1;
        while (i < n) : (i += 1) {
            const tmp = items[i];
            var k: usize = i;
            var j: usize = i - 1;
            while (less(tmp, items[j])) {
                items[k] = items[j];
                k = j;
                if (j == 0) break;
                j -= 1;
            }
            items[k] = tmp;
        }
        return;
    }
    var g: usize = if (n < 57) 2 else 0;
    while (g < shell_gaps.len) : (g += 1) {
        const gap = shell_gaps[g];
        var i: usize = gap;
        while (i < n) : (i += 1) {
            const tmp = items[i];
            var j: usize = i;
            while (j >= gap and less(tmp, items[j - gap])) : (j -= gap) {
                items[j] = items[j - gap];
            }
            items[j] = tmp;
        }
    }
}

/// The reference's `BrotliSetDepth`: walk the finished pool from the root,
/// assigning each leaf its depth; fails when a depth would pass `max_depth`,
/// which sends `createTree` back around with the counts floored higher.
fn setDepth(root: usize, pool: []const Node, depth: []u8, max_depth: u8) bool {
    var stack: [16]i32 = undefined;
    var level: i32 = 0;
    var p: usize = root;
    stack[0] = -1;
    while (true) {
        if (pool[p].left >= 0) {
            level += 1;
            if (level > max_depth) return false;
            stack[@intCast(level)] = pool[p].value;
            p = @intCast(pool[p].left);
            continue;
        }
        depth[@intCast(pool[p].value)] = @intCast(level);
        while (level >= 0 and stack[@intCast(level)] == -1) level -= 1;
        if (level < 0) return true;
        p = @intCast(stack[@intCast(level)]);
        stack[@intCast(level)] = -1;
    }
}

/// The reference's `BrotliCreateHuffmanTree`: a Huffman tree over `data`'s
/// population counts, no deeper than `tree_limit` bits. `tree` is the
/// 2 * data.len + 1 node scratch; `depth` receives the per-symbol depths.
///
/// The retry loop is the depth guarantee: when the natural tree is too deep,
/// every count below `count_limit` is faked up to it and the merge repeats,
/// which flattens the tree until it fits.
pub fn createTree(data: []const u32, tree_limit: u8, tree: []Node, depth: []u8) void {
    var count_limit: u32 = 1;
    while (true) : (count_limit *%= 2) {
        var n: usize = 0;
        var i: usize = data.len;
        while (i != 0) {
            i -= 1;
            if (data[i] != 0) {
                tree[n] = .{
                    .count = @max(data[i], count_limit),
                    .left = -1,
                    .value = @intCast(i),
                };
                n += 1;
            }
        }
        if (n == 1) {
            // A single symbol: one bit, the reference's special case.
            depth[@intCast(tree[0].value)] = 1;
            break;
        }
        sortItems(tree[0..n], lessThan);
        tree[n] = sentinel;
        tree[n + 1] = sentinel;
        var leaf: usize = 0;
        var parent: usize = n + 1;
        var k: usize = n - 1;
        while (k != 0) : (k -= 1) {
            var left: usize = undefined;
            var right: usize = undefined;
            if (tree[leaf].count <= tree[parent].count) {
                left = leaf;
                leaf += 1;
            } else {
                left = parent;
                parent += 1;
            }
            if (tree[leaf].count <= tree[parent].count) {
                right = leaf;
                leaf += 1;
            } else {
                right = parent;
                parent += 1;
            }
            const end = 2 * n - k;
            tree[end] = .{
                .count = tree[left].count +% tree[right].count,
                .left = @intCast(left),
                .value = @intCast(right),
            };
            tree[end + 1] = sentinel;
        }
        if (setDepth(2 * n - 1, tree, depth, tree_limit)) break;
    }
}

/// §3.2's canonical assignment, the reference's
/// `BrotliConvertBitDepthsToSymbols`: sort by depth, then by symbol, and
/// number the codes in that order. `bits[s]` holds the code in transmission
/// order (the low `depth[s]` bits, first bit in bit 0).
pub fn convertBitDepthsToSymbols(depth: []const u8, bits: []u16) void {
    var bl_count: [16]u16 = @splat(0);
    var next_code: [16]u16 = @splat(0);
    for (depth) |d| bl_count[d] += 1;
    bl_count[0] = 0;
    var code: u32 = 0;
    for (1..16) |i| {
        code = (code + bl_count[i - 1]) << 1;
        next_code[i] = @intCast(code);
    }
    for (depth, 0..) |d, symbol| {
        if (d != 0) {
            bits[symbol] = @bitReverse(next_code[d]) >> @intCast(16 - @as(u5, @intCast(d)));
            next_code[d] += 1;
        }
    }
}

/// The reference's `BrotliWriteHuffmanTreeRepetitions`: a run of a non-zero
/// length, as 16-repeat symbols (the extra 2 bits are the count low bits) or
/// literal lengths. The repeats are emitted backwards and then reversed —
/// the reference's arithmetic, ported as written.
fn writeRepetitions(
    previous_value: u8,
    value: u8,
    repetitions: usize,
    tree: []u8,
    extra_bits: []u8,
    tree_size: *usize,
) void {
    assert(repetitions > 0);
    var reps = repetitions;
    if (previous_value != value) {
        tree[tree_size.*] = value;
        extra_bits[tree_size.*] = 0;
        tree_size.* += 1;
        reps -= 1;
    }
    if (reps == 7) {
        tree[tree_size.*] = value;
        extra_bits[tree_size.*] = 0;
        tree_size.* += 1;
        reps -= 1;
    }
    if (reps < 3) {
        for (0..reps) |_| {
            tree[tree_size.*] = value;
            extra_bits[tree_size.*] = 0;
            tree_size.* += 1;
        }
        return;
    }
    const start = tree_size.*;
    reps -= 3;
    while (true) {
        tree[tree_size.*] = 16;
        extra_bits[tree_size.*] = @truncate(reps & 0x3);
        tree_size.* += 1;
        reps >>= 2;
        if (reps == 0) break;
        reps -= 1;
    }
    std.mem.reverse(u8, tree[start..tree_size.*]);
    std.mem.reverse(u8, extra_bits[start..tree_size.*]);
}

/// The reference's `BrotliWriteHuffmanTreeRepetitionsZeros`: a run of zeros,
/// as 17-repeat symbols (the extra 3 bits are the count low bits).
fn writeRepetitionsZeros(
    repetitions: usize,
    tree: []u8,
    extra_bits: []u8,
    tree_size: *usize,
) void {
    var reps = repetitions;
    if (reps == 11) {
        tree[tree_size.*] = 0;
        extra_bits[tree_size.*] = 0;
        tree_size.* += 1;
        reps -= 1;
    }
    if (reps < 3) {
        for (0..reps) |_| {
            tree[tree_size.*] = 0;
            extra_bits[tree_size.*] = 0;
            tree_size.* += 1;
        }
        return;
    }
    const start = tree_size.*;
    reps -= 3;
    while (true) {
        tree[tree_size.*] = 17;
        extra_bits[tree_size.*] = @truncate(reps & 0x7);
        tree_size.* += 1;
        reps >>= 3;
        if (reps == 0) break;
        reps -= 1;
    }
    std.mem.reverse(u8, tree[start..tree_size.*]);
    std.mem.reverse(u8, extra_bits[start..tree_size.*]);
}

/// The reference's `DecideOverRleUse`: 16/17 runs are only profitable on
/// long-enough data, and only when the runs dominate.
fn decideOverRleUse(depth: []const u8) struct { non_zero: bool, zero: bool } {
    var total_reps_zero: usize = 0;
    var total_reps_non_zero: usize = 0;
    var count_reps_zero: usize = 1;
    var count_reps_non_zero: usize = 1;
    var i: usize = 0;
    while (i < depth.len) {
        const value = depth[i];
        var reps: usize = 1;
        var k = i + 1;
        while (k < depth.len and depth[k] == value) : (k += 1) reps += 1;
        if (reps >= 3 and value == 0) {
            total_reps_zero += reps;
            count_reps_zero += 1;
        }
        if (reps >= 4 and value != 0) {
            total_reps_non_zero += reps;
            count_reps_non_zero += 1;
        }
        i += reps;
    }
    return .{
        .non_zero = total_reps_non_zero > count_reps_non_zero * 2,
        .zero = total_reps_zero > count_reps_zero * 2,
    };
}

/// The reference's `BrotliWriteHuffmanTree`: serialize a depth sequence into
/// (symbol, extra-bits) pairs for the code-length code. Trailing zeros are
/// dropped, the first length is "the previous length is taken to be 8", and
/// the run-length symbols are §3.5's 16 (repeat a non-zero length) and 17
/// (repeat zero).
pub fn writeHuffmanTree(
    depth: []const u8,
    tree: []u8,
    extra_bits: []u8,
    tree_size: *usize,
) void {
    var previous_value: u8 = 8;
    var new_length = depth.len;
    for (0..depth.len) |i| {
        if (depth[depth.len - i - 1] == 0) {
            new_length -= 1;
        } else {
            break;
        }
    }
    var use_rle_for_non_zero = false;
    var use_rle_for_zero = false;
    if (depth.len > 50) {
        const use = decideOverRleUse(depth[0..new_length]);
        use_rle_for_non_zero = use.non_zero;
        use_rle_for_zero = use.zero;
    }
    var i: usize = 0;
    while (i < new_length) {
        const value = depth[i];
        var reps: usize = 1;
        if ((value != 0 and use_rle_for_non_zero) or (value == 0 and use_rle_for_zero)) {
            var k = i + 1;
            while (k < new_length and depth[k] == value) : (k += 1) reps += 1;
        }
        if (value == 0) {
            writeRepetitionsZeros(reps, tree, extra_bits, tree_size);
        } else {
            writeRepetitions(previous_value, value, reps, tree, extra_bits, tree_size);
            previous_value = value;
        }
        i += reps;
    }
}

// ---------------------------------------------------------------------------
// Tree emission (§3.4, §3.5) and the fast builder
// ---------------------------------------------------------------------------

/// The per-tree scratch for the general emission's §3.5 run-length
/// serialization. Every caller owns one (the one-shot's `Scratch`, a fragment
/// arena, or a local stack variable).
pub const EmitScratch = struct {
    tree_symbols: [704]u8 = undefined,
    tree_extra_bits: [704]u8 = undefined,
    code_length_depth: [18]u8 = undefined,
    code_length_bits: [18]u16 = undefined,
};

/// §3.4's simple form: the two-bit form code, NSYM-1, the symbols in
/// depth-sorted order, and the tree-select bit at NSYM 4.
fn storeSimpleHuffmanTree(
    comptime W: type,
    w: *W,
    depths: []const u8,
    symbols: []usize,
    max_bits: u6,
) EmitError!void {
    try w.writeBits(1, 2);
    try w.writeBits(symbols.len - 1, 2);
    // The reference's in-place selection sort: by depth, ascending.
    for (0..symbols.len) |i| {
        for (i + 1..symbols.len) |j| {
            if (depths[symbols[j]] < depths[symbols[i]]) {
                const tmp = symbols[j];
                symbols[j] = symbols[i];
                symbols[i] = tmp;
            }
        }
    }
    for (symbols) |symbol| try w.writeBits(symbol, max_bits);
    if (symbols.len == 4) try w.writeBits(@intFromBool(depths[symbols[0]] == 1), 1);
}

/// §3.5's static code for the code-length code's own lengths: symbols 0-5
/// with the fixed bit patterns.
const code_length_order = [18]u8{ 1, 2, 3, 4, 0, 5, 17, 6, 16, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
const code_length_symbols = [6]u8{ 0, 7, 3, 2, 1, 15 };
const code_length_bit_lengths = [6]u8{ 2, 4, 3, 2, 2, 4 };

/// §3.5 — `BrotliStoreHuffmanTreeOfHuffmanTreeToBitMask`: HSKIP and the
/// code-length code's own lengths, in the fixed order, with trailing zeros
/// dropped.
fn storeCodeLengthCode(
    comptime W: type,
    w: *W,
    num_codes: usize,
    depths: []const u8,
) EmitError!void {
    var skip_some: usize = 0;
    var codes_to_store: usize = code_length_order.len;
    if (num_codes > 1) {
        while (codes_to_store > 0) : (codes_to_store -= 1) {
            if (depths[code_length_order[codes_to_store - 1]] != 0) break;
        }
    }
    if (depths[code_length_order[0]] == 0 and depths[code_length_order[1]] == 0) {
        skip_some = 2;
        if (depths[code_length_order[2]] == 0) skip_some = 3;
    }
    try w.writeBits(skip_some, 2);
    var i = skip_some;
    while (i < codes_to_store) : (i += 1) {
        const l = depths[code_length_order[i]];
        try w.writeBits(code_length_symbols[l], @intCast(code_length_bit_lengths[l]));
    }
}

/// §3.5 — `BrotliStoreHuffmanTreeToBitMask`: the serialized depth sequence
/// under the code-length code, plus the 16/17 repeats' extra bits.
fn storeTreeToBitMask(
    comptime W: type,
    w: *W,
    symbols: []const u8,
    extra_bits: []const u8,
    depths: []const u8,
    bits: []const u16,
) EmitError!void {
    for (symbols, extra_bits) |symbol, extra| {
        try w.writeBits(bits[symbol], @intCast(depths[symbol]));
        switch (symbol) {
            16 => try w.writeBits(extra, 2),
            17 => try w.writeBits(extra, 3),
            else => {},
        }
    }
}

/// §3.5 — `BrotliStoreHuffmanTree`: the complex form. The depth sequence is
/// run-length serialized, the code-length code is built over the 18 symbols
/// (tree limit 5), and both are emitted.
pub fn storeHuffmanTree(
    comptime W: type,
    w: *W,
    depths: []const u8,
    tree: []Node,
    scratch: *EmitScratch,
) EmitError!void {
    var tree_size: usize = 0;
    writeHuffmanTree(depths, &scratch.tree_symbols, &scratch.tree_extra_bits, &tree_size);
    var histogram: [18]u32 = @splat(0);
    for (scratch.tree_symbols[0..tree_size]) |symbol| histogram[symbol] += 1;
    var num_codes: usize = 0;
    var code: usize = 0;
    for (histogram, 0..) |count, i| {
        if (count != 0) {
            if (num_codes == 0) {
                code = i;
                num_codes = 1;
            } else if (num_codes == 1) {
                num_codes = 2;
                break;
            }
        }
    }
    const cl_depth = &scratch.code_length_depth;
    fastmem.set(u8, cl_depth, 0);
    createTree(&histogram, 5, tree, cl_depth);
    convertBitDepthsToSymbols(cl_depth, &scratch.code_length_bits);
    try storeCodeLengthCode(W, w, num_codes, cl_depth);
    if (num_codes == 1) cl_depth[code] = 0;
    try storeTreeToBitMask(
        W,
        w,
        scratch.tree_symbols[0..tree_size],
        scratch.tree_extra_bits[0..tree_size],
        cl_depth,
        &scratch.code_length_bits,
    );
}

/// The reference's `BuildAndStoreHuffmanTree`: count the used symbols; one
/// symbol takes the four-bit form, up to four the simple form, and the rest
/// the complex form.
pub fn buildAndStoreHuffmanTree(
    comptime W: type,
    w: *W,
    histogram: []const u32,
    alphabet_size: u16,
    tree: []Node,
    depths: []u8,
    bits: []u16,
    scratch: *EmitScratch,
) EmitError!void {
    var count: usize = 0;
    var s4: [4]usize = @splat(0);
    for (histogram, 0..) |count_i, i| {
        if (count_i != 0) {
            if (count < 4) {
                s4[count] = i;
            } else if (count > 4) {
                break;
            }
            count += 1;
        }
    }
    var max_bits: u6 = 0;
    var counter = alphabet_size - 1;
    while (counter != 0) : (counter >>= 1) max_bits += 1;
    if (count <= 1) {
        try w.writeBits(1, 4);
        try w.writeBits(s4[0], max_bits);
        depths[s4[0]] = 0;
        bits[s4[0]] = 0;
        return;
    }
    fastmem.set(u8, depths[0..histogram.len], 0);
    createTree(histogram, 15, tree, depths);
    convertBitDepthsToSymbols(depths[0..histogram.len], bits[0..histogram.len]);
    if (count <= 4) {
        try storeSimpleHuffmanTree(W, w, depths, s4[0..count], max_bits);
    } else {
        try storeHuffmanTree(W, w, depths[0..histogram.len], tree, scratch);
    }
}

/// §3.5's static code-length code, 40 bits.
fn storeStaticCodeLengthCode(comptime W: type, w: *W) EmitError!void {
    try w.writeBits(0x000000FF55555554, 40);
}

/// q2's `StoreStaticCommandHuffmanTree`: 59 bits (56 + 3 zero).
pub fn storeStaticCommandHuffmanTree(comptime W: type, w: *W) EmitError!void {
    try w.writeBits(0x0092624416307003, 56);
    try w.writeBits(0, 3);
}

/// q2's `StoreStaticDistanceHuffmanTree`: 28 bits.
pub fn storeStaticDistanceHuffmanTree(comptime W: type, w: *W) EmitError!void {
    try w.writeBits(0x000000000369DC03, 28);
}

/// The reference's `BrotliBuildAndStoreHuffmanTreeFast`: the fast builder
/// used by q0/q1's literal trees and q2's fresh trees. It sorts by count
/// only (no symbol tie-break), caps depth at 14, and in the complex form
/// always emits the fixed 40-bit code-length code and the precomputed RLE
/// tables from `entropy_encode_static.h`. `histogram_total` is the sum of
/// the histogram's counts; the builder trims its alphabet at the highest
/// symbol the total accounts for.
pub fn buildAndStoreHuffmanTreeFast(
    comptime W: type,
    w: *W,
    histogram: []const u32,
    histogram_total: usize,
    max_bits: u6,
    depth: []u8,
    bits_table: []u16,
    tree: []Node,
) EmitError!void {
    var count: usize = 0;
    var symbols: [4]usize = @splat(0);
    var length: usize = 0;
    var total = histogram_total;
    while (total != 0) {
        if (histogram[length] != 0) {
            if (count < 4) symbols[count] = length;
            count += 1;
            total -= histogram[length];
        }
        length += 1;
    }
    if (count <= 1) {
        try w.writeBits(1, 4);
        try w.writeBits(symbols[0], max_bits);
        depth[symbols[0]] = 0;
        bits_table[symbols[0]] = 0;
        return;
    }
    fastmem.set(u8, depth[0..length], 0);
    var count_limit: u32 = 1;
    while (true) : (count_limit *%= 2) {
        var node_index: usize = 0;
        var l = length;
        while (l != 0) {
            l -= 1;
            if (histogram[l] != 0) {
                tree[node_index] = .{
                    .count = @max(histogram[l], count_limit),
                    .left = -1,
                    .value = @intCast(l),
                };
                node_index += 1;
            }
        }
        const n = node_index;
        sortItems(tree[0..n], lessFast);
        tree[n] = sentinel;
        tree[n + 1] = sentinel;
        var i: usize = 0;
        var j: usize = n + 1;
        var k: usize = n - 1;
        while (k > 0) : (k -= 1) {
            var left: usize = undefined;
            var right: usize = undefined;
            if (tree[i].count <= tree[j].count) {
                left = i;
                i += 1;
            } else {
                left = j;
                j += 1;
            }
            if (tree[i].count <= tree[j].count) {
                right = i;
                i += 1;
            } else {
                right = j;
                j += 1;
            }
            const parent_index = 2 * n - k;
            tree[parent_index] = .{
                .count = tree[left].count +% tree[right].count,
                .left = @intCast(left),
                .value = @intCast(right),
            };
            tree[parent_index + 1] = sentinel;
        }
        if (setDepth(2 * n - 1, tree, depth, 14)) break;
    }
    convertBitDepthsToSymbols(depth[0..length], bits_table[0..length]);
    if (count <= 4) {
        try w.writeBits(1, 2);
        try w.writeBits(count - 1, 2);
        for (0..count) |i| {
            for (i + 1..count) |j| {
                if (depth[symbols[j]] < depth[symbols[i]]) {
                    const tmp = symbols[j];
                    symbols[j] = symbols[i];
                    symbols[i] = tmp;
                }
            }
        }
        for (symbols[0..count]) |symbol| try w.writeBits(symbol, max_bits);
        if (count == 4) try w.writeBits(@intFromBool(depth[symbols[0]] == 1), 1);
        return;
    }
    try storeStaticCodeLengthCode(W, w);
    var previous_value: u8 = 8;
    var pos: usize = 0;
    while (pos < length) {
        const value = depth[pos];
        var reps: usize = 1;
        var k = pos + 1;
        while (k < length and depth[k] == value) : (k += 1) reps += 1;
        pos += reps;
        if (value == 0) {
            try w.writeBits(
                static_tables.zero_reps_bits[reps],
                @intCast(static_tables.zero_reps_depth[reps]),
            );
        } else {
            if (previous_value != value) {
                try w.writeBits(
                    static_tables.code_length_bits[value],
                    @intCast(static_tables.code_length_depth[value]),
                );
                reps -= 1;
            }
            if (reps < 3) {
                while (reps != 0) {
                    reps -= 1;
                    try w.writeBits(
                        static_tables.code_length_bits[value],
                        @intCast(static_tables.code_length_depth[value]),
                    );
                }
            } else {
                reps -= 3;
                try w.writeBits(
                    static_tables.nonzero_reps_bits[reps],
                    @intCast(static_tables.nonzero_reps_depth[reps]),
                );
            }
            previous_value = value;
        }
    }
}

// ---------------------------------------------------------------------------
// Tests: the §3.2 assignment against the RFC's own worked example, and the
// builder's invariants.
// ---------------------------------------------------------------------------

const testing = std.testing;

test "canonical assignment: §3.2's own example" {
    // RFC 7932 §3.2: lengths (2, 1, 3, 3) for ABCD give A=10, B=0, C=110,
    // D=111, read most significant bit first; `bits` holds the transmitted
    // order (low bit first).
    var depth: [4]u8 = .{ 2, 1, 3, 3 };
    var bits: [4]u16 = @splat(0);
    convertBitDepthsToSymbols(&depth, &bits);
    try testing.expectEqual(@as(u16, 0b01), bits[0]); // "10"
    try testing.expectEqual(@as(u16, 0b0), bits[1]); // "0"
    try testing.expectEqual(@as(u16, 0b011), bits[2]); // "110"
    try testing.expectEqual(@as(u16, 0b111), bits[3]); // "111"
}

test "the builder respects the depth limit on a pathological histogram" {
    // Fibonacci counts force the natural tree deep; the count-limit retry
    // must still land every depth at or under 15.
    var histo: [32]u32 = @splat(0);
    var a: u32 = 1;
    var b: u32 = 1;
    for (&histo) |*h| {
        h.* = a;
        const next = a +% b;
        a = b;
        b = next;
    }
    var tree: [2 * 32 + 1]Node = undefined;
    var depth: [32]u8 = @splat(0);
    createTree(&histo, 15, &tree, &depth);
    var used: usize = 0;
    for (depth) |d| {
        try testing.expect(d <= 15);
        if (d != 0) used += 1;
    }
    try testing.expectEqual(@as(usize, 32), used);
}

test "the builder is deterministic and its depths are a complete code" {
    var histo: [64]u32 = @splat(0);
    histo[0] = 100;
    histo[3] = 7;
    histo[9] = 55;
    histo[63] = 1;
    var tree: [2 * 64 + 1]Node = undefined;
    var depth_a: [64]u8 = @splat(0);
    var depth_b: [64]u8 = @splat(0);
    createTree(&histo, 15, &tree, &depth_a);
    createTree(&histo, 15, &tree, &depth_b);
    try testing.expectEqualSlices(u8, &depth_a, &depth_b);
    // Kraft equality at the 15-bit scale.
    var space: i32 = 1 << 15;
    for (depth_a) |d| {
        if (d != 0) space -= @as(i32, 1) << @intCast(15 - @as(u4, @intCast(d)));
    }
    try testing.expectEqual(@as(i32, 0), space);
}

test "the RLE serialization round-trips through the reference's arithmetic" {
    // A depth sequence with a long zero run and a long non-zero run: the 17
    // and 16 repeat symbols must describe it exactly.
    var depth: [80]u8 = @splat(0);
    for (depth[10..70]) |*d| d.* = 5;
    var tree: [80]u8 = @splat(0);
    var extra: [80]u8 = @splat(0);
    var tree_size: usize = 0;
    writeHuffmanTree(&depth, &tree, &extra, &tree_size);
    try testing.expect(tree_size > 0);
    // Replay the symbols and expect the original sequence.
    var replayed: [80]u8 = @splat(0);
    var pos: usize = 0;
    var prev: u8 = 8;
    var repeat: usize = 0;
    var repeat_len: u8 = 8;
    for (tree[0..tree_size], extra[0..tree_size]) |symbol, bits| {
        if (symbol < 16) {
            replayed[pos] = symbol;
            pos += 1;
            repeat = 0;
            if (symbol != 0) prev = symbol;
            continue;
        }
        const target: u8 = if (symbol == 16) prev else 0;
        if (repeat_len != target) {
            repeat = 0;
            repeat_len = target;
        }
        var count = repeat;
        const width: u5 = if (symbol == 16) 2 else 3;
        if (count > 0) count = (count - 2) << width;
        count += bits + 3;
        const added = count - repeat;
        for (replayed[pos..][0..added]) |*d| d.* = target;
        pos += added;
        repeat = count;
    }
    // The trailing zeros are dropped on the wire, so compare the prefix.
    try testing.expectEqualSlices(u8, depth[0..pos], replayed[0..pos]);
    for (depth[pos..]) |d| try testing.expectEqual(@as(u8, 0), d);
}
