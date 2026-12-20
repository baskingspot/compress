//! The bzip2 encoder's Huffman layer and MSB-first bit writer.
//!
//! Ports libbzip2 1.0.8's `BZ2_hbMakeCodeLengths`, `BZ2_hbAssignCodes`, and
//! `sendMTFValues` (`C:huffman.c:25-166`, `C:compress.c:239-598`), plus the
//! bit writer's `bsW`/`bsNEEDW`/`bsFinishWrite` (`C:compress.c:37-89`).
//! Byte parity requires the reference's exact heap ordering, weight
//! arithmetic, rescale loop, tree-count thresholds, selector tie breaks, and
//! bit packing: the Huffman tables and selector list are written into the
//! stream, so any different tie changes the bytes.
//!
//! Everything is caller-owned slices: the `Tables` scratch lives in the
//! encoder workspace and `BitWriter` writes into a caller-provided scratch
//! slice. Nothing is allocated.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const common = @import("common.zig");

/// `C:huffman.c:125-140` — 1.0.3+ caps code lengths at 17 bits (the decoder
/// still accepts up to 20 for older streams).
pub const max_code_len: u8 = 17;
/// `C:compress.c:41-47` — the bit writer's shift ceiling for one `write`.
pub const max_write_bits: u6 = 24;

/// The per-block Huffman scratch (`EState`'s arrays, `C:bzlib_private.h:
/// 283-291`): code lengths, canonical codes, accumulated frequencies,
/// selectors, and the selector MTF list.
pub const Tables = struct {
    /// `C:compress.c:283` — per-tree code lengths.
    len: [common.n_groups][common.max_alpha_size]u8,
    /// `C:compress.c:284` — per-tree canonical codes.
    code: [common.n_groups][common.max_alpha_size]i32,
    /// `C:compress.c:285` — per-tree symbol frequencies for the iteration.
    rfreq: [common.n_groups][common.max_alpha_size]i32,
    /// `C:compress.c:281` — the chosen tree per 50-symbol group.
    selector: [common.max_selectors]u8,
    /// `C:compress.c:282` — the selector list MTF-coded.
    selector_mtf: [common.max_selectors]u8,
};

/// `C:compress.c:37-89` — the MSB-first bit writer: `buff` holds the pending
/// bits left-aligned in its top `live` bits, bytes flush from the top
/// whenever at least 8 bits are pending, and `finish` pads the final partial
/// byte with zero bits. `live` is signed so `finish` can leave it in
/// -7..0 exactly as the reference does; a live writer's `live` is 0..31.
pub const BitWriter = struct {
    /// The output byte slice; `len` is the number of complete bytes written.
    bytes: []u8,
    len: usize,
    buff: u32,
    live: i32,

    pub fn init(bytes: []u8) BitWriter {
        return .{ .bytes = bytes, .len = 0, .buff = 0, .live = 0 };
    }

    /// `C:compress.c:44-47` (`bsNEEDW`) — flush complete bytes from the top
    /// of the accumulator.
    fn needW(self: *BitWriter) void {
        while (self.live >= 8) {
            assert(self.len < self.bytes.len);
            self.bytes[self.len] = @truncate(self.buff >> 24);
            self.len += 1;
            self.buff <<= 8;
            self.live -= 8;
        }
    }

    /// `C:compress.c:62-68` (`bsW`, `C:compress.c:72-78`) — write the low
    /// `n` bits of `v`, most significant bit first. `v` must fit in `n`
    /// bits; the reference does not mask, so neither does this.
    pub fn write(self: *BitWriter, n: u6, v: u32) void {
        assert(n >= 1);
        assert(n <= max_write_bits);
        assert((v >> @intCast(n)) == 0);
        self.needW();
        assert(self.live >= 0);
        assert(self.live <= 7);
        const shift: u5 = @intCast(32 - self.live - @as(i32, n));
        self.buff |= v << shift;
        self.live += @intCast(n);
    }

    /// `C:compress.c:81-88` (`bsPutUChar`) — one byte, MSB-first.
    pub fn writeByte(self: *BitWriter, byte: u8) void {
        self.write(8, byte);
    }

    /// `C:compress.c:91-100` (`bsPutUInt32`) — four bytes in big-endian bit
    /// order.
    pub fn writeU32(self: *BitWriter, value: u32) void {
        self.writeByte(@truncate(value >> 24));
        self.writeByte(@truncate(value >> 16));
        self.writeByte(@truncate(value >> 8));
        self.writeByte(@truncate(value));
    }

    /// `C:compress.c:51-58` (`bsFinishWrite`) — flush every remaining bit,
    /// padding the last byte with low zero bits.
    pub fn finish(self: *BitWriter) void {
        while (self.live > 0) {
            assert(self.len < self.bytes.len);
            self.bytes[self.len] = @truncate(self.buff >> 24);
            self.len += 1;
            self.buff <<= 8;
            self.live -= 8;
        }
    }
};

const UpHeap = struct {
    fn up(heap: []i32, weight: []const i32, z: i32) void {
        var zz = z;
        const tmp = heap[@intCast(zz)];
        while (weight[@intCast(tmp)] < weight[@intCast(heap[@intCast(zz >> 1)])]) {
            heap[@intCast(zz)] = heap[@intCast(zz >> 1)];
            zz >>= 1;
        }
        heap[@intCast(zz)] = tmp;
    }

    fn down(heap: []i32, weight: []const i32, n_heap: i32, z: i32) void {
        var zz = z;
        const tmp = heap[@intCast(zz)];
        while (true) {
            var yy = zz << 1;
            if (yy > n_heap) break;
            if (yy < n_heap and
                weight[@intCast(heap[@intCast(yy + 1)])] <
                    weight[@intCast(heap[@intCast(yy)])])
            {
                yy += 1;
            }
            if (weight[@intCast(tmp)] < weight[@intCast(heap[@intCast(yy)])]) break;
            heap[@intCast(zz)] = heap[@intCast(yy)];
            zz = yy;
        }
        heap[@intCast(zz)] = tmp;
    }
};

/// `C:huffman.c:30-34` — the node weight packing: high 24 bits are the
/// frequency weight, the low byte is the tree depth.
fn addWeights(w1: i32, w2: i32) i32 {
    const sum = (w1 & ~@as(i32, 0xFF)) + (w2 & ~@as(i32, 0xFF));
    const depth = 1 + @max(w1 & 0xFF, w2 & 0xFF);
    return sum | depth;
}

/// `C:huffman.c:63-148` (`BZ2_hbMakeCodeLengths`) — the deterministic heap
/// Huffman with a 17-bit length cap. Weights are `(freq == 0 ? 1 : freq) <<
/// 8`; when a tree exceeds `max_code_len` (17), every leaf weight is
/// rescaled `(1 + weight/2) << 8` and the tree rebuilt, exactly as the
/// reference does.
pub fn makeCodeLengths(lengths: []u8, freq: []const i32, alpha_size: usize) void {
    assert(alpha_size >= 1);
    assert(alpha_size <= common.max_alpha_size);
    assert(lengths.len >= alpha_size);
    assert(freq.len >= alpha_size);

    var heap: [common.max_alpha_size + 2]i32 = undefined;
    var weight: [common.max_alpha_size * 2]i32 = undefined;
    var parent: [common.max_alpha_size * 2]i32 = undefined;

    for (0..alpha_size) |i| {
        const f = freq[i];
        assert(f >= 0);
        const w: i32 = if (f == 0) 1 else f;
        weight[i + 1] = w << 8;
    }

    while (true) {
        var n_nodes: i32 = @intCast(alpha_size);
        var n_heap: i32 = 0;
        heap[0] = 0;
        weight[0] = 0;
        parent[0] = -2;

        var i: i32 = 1;
        while (i <= @as(i32, @intCast(alpha_size))) : (i += 1) {
            parent[@intCast(i)] = -1;
            n_heap += 1;
            heap[@intCast(n_heap)] = i;
            UpHeap.up(&heap, &weight, n_heap);
        }
        assert(n_heap < common.max_alpha_size + 2);

        while (n_heap > 1) {
            const n1 = heap[1];
            heap[1] = heap[@intCast(n_heap)];
            n_heap -= 1;
            UpHeap.down(&heap, &weight, n_heap, 1);
            const n2 = heap[1];
            heap[1] = heap[@intCast(n_heap)];
            n_heap -= 1;
            UpHeap.down(&heap, &weight, n_heap, 1);
            n_nodes += 1;
            parent[@intCast(n1)] = n_nodes;
            parent[@intCast(n2)] = n_nodes;
            weight[@intCast(n_nodes)] = addWeights(
                weight[@intCast(n1)],
                weight[@intCast(n2)],
            );
            parent[@intCast(n_nodes)] = -1;
            n_heap += 1;
            heap[@intCast(n_heap)] = n_nodes;
            UpHeap.up(&heap, &weight, n_heap);
        }
        assert(n_nodes < common.max_alpha_size * 2);

        var too_long = false;
        i = 1;
        while (i <= @as(i32, @intCast(alpha_size))) : (i += 1) {
            var depth: i32 = 0;
            var k: i32 = i;
            while (parent[@intCast(k)] >= 0) {
                k = parent[@intCast(k)];
                depth += 1;
            }
            lengths[@intCast(i - 1)] = @truncate(@as(u32, @intCast(depth)));
            if (depth > max_code_len) too_long = true;
        }
        if (!too_long) break;

        // C:huffman.c:138-143 — rescale the leaf weights and retry.
        i = 1;
        while (i <= @as(i32, @intCast(alpha_size))) : (i += 1) {
            var j: i32 = weight[@intCast(i)] >> 8;
            j = 1 + @divTrunc(j, 2);
            weight[@intCast(i)] = j << 8;
        }
    }
}

/// `C:huffman.c:152-166` (`BZ2_hbAssignCodes`) — canonical codes in
/// ascending length then symbol order.
pub fn assignCodes(
    codes: []i32,
    lengths: []const u8,
    min_len: u8,
    max_len: u8,
    alpha_size: usize,
) void {
    assert(alpha_size >= 1);
    assert(min_len >= 1);
    assert(max_len <= max_code_len);
    assert(min_len <= max_len);
    assert(codes.len >= alpha_size);
    assert(lengths.len >= alpha_size);
    var vec: i32 = 0;
    var n: u8 = min_len;
    while (n <= max_len) : (n += 1) {
        for (0..alpha_size) |i| {
            if (lengths[i] == n) {
                codes[i] = vec;
                vec += 1;
            }
        }
        vec <<= 1;
    }
}

/// The tree-count heuristic (`C:compress.c:300-306`): `nMTF < 200/600/1200/
/// 2400` selects 2/3/4/5 trees, otherwise 6.
pub fn treeCount(n_mtf: u32) usize {
    if (n_mtf < 200) return 2;
    if (n_mtf < 600) return 3;
    if (n_mtf < 1200) return 4;
    if (n_mtf < 2400) return 5;
    return 6;
}

/// `C:compress.c:239-598` (`sendMTFValues`) — optimize the Huffman tables
/// and selectors over `mtfv[0..n_mtf]`, then write the symbol map, the
/// selector list, the code-length tables, and the coded symbols to `writer`.
///
/// `tables` is scratch reused across blocks; its `len`, `code`, `selector`,
/// and `selector_mtf` fields are fully written here. `mtf_freq` holds the
/// symbol histogram from `generateMtfValues`, `in_use` the block's byte map.
/// `writer` continues the stream's bit state (the caller carries `buff`/
/// `live` across blocks and resets the byte count per block).
pub fn sendMtfValues(
    tables: *Tables,
    mtfv: []const u16,
    n_mtf: u32,
    n_in_use: u32,
    mtf_freq: *const [common.max_alpha_size]i32,
    in_use: *const [256]bool,
    writer: *BitWriter,
) void {
    assert(n_mtf > 0);
    assert(mtfv.len >= n_mtf);
    assert(n_in_use >= 1);
    assert(n_in_use <= 256);
    const alpha_size: usize = @intCast(n_in_use + 2);
    assert(alpha_size >= 3);
    assert(alpha_size <= common.max_alpha_size);

    for (0..common.n_groups) |t| {
        for (0..alpha_size) |v| tables.len[t][v] = 15;
    }

    const n_groups: usize = treeCount(n_mtf);
    const alpha_i: i32 = @intCast(alpha_size);
    const n_groups_i: i32 = @intCast(n_groups);

    // C:compress.c:310-345 — split the alphabet into nGroups cumulative
    // frequency segments. seg index is nPart-1; the loop walks down.
    var n_part: i32 = n_groups_i;
    var rem_f: i32 = @intCast(n_mtf);
    var gs: i32 = 0;
    while (n_part > 0) {
        const t_freq: i32 = @divTrunc(rem_f, n_part);
        var ge: i32 = gs - 1;
        var a_freq: i32 = 0;
        while (a_freq < t_freq and ge < alpha_i - 1) {
            ge += 1;
            a_freq += mtf_freq[@intCast(ge)];
        }
        if (ge > gs and n_part != n_groups_i and n_part != 1 and
            (@rem(n_groups_i - n_part, 2) == 1))
        {
            a_freq -= mtf_freq[@intCast(ge)];
            ge -= 1;
        }
        const tree_idx: usize = @intCast(n_part - 1);
        var v: i32 = 0;
        while (v < alpha_i) : (v += 1) {
            tables.len[tree_idx][@intCast(v)] = if (v >= gs and v <= ge) 0 else 15;
        }
        n_part -= 1;
        gs = ge + 1;
        rem_f -= a_freq;
    }

    // C:compress.c:347-452 — four iterations of selector selection and
    // frequency-driven tree rebuilding.
    var n_selectors: usize = 0;
    var iter: usize = 0;
    while (iter < 4) : (iter += 1) {
        for (0..n_groups) |t| {
            for (0..alpha_size) |v| tables.rfreq[t][v] = 0;
        }
        n_selectors = 0;
        var group_start: usize = 0;
        while (true) {
            if (group_start >= n_mtf) break;
            const group_end: usize = @min(
                group_start + common.group_size - 1,
                @as(usize, n_mtf) - 1,
            );
            var cost: [common.n_groups]u32 = @splat(0);
            var i: usize = group_start;
            while (i <= group_end) : (i += 1) {
                const icv: usize = mtfv[i];
                var t: usize = 0;
                while (t < n_groups) : (t += 1) {
                    cost[t] += tables.len[t][icv];
                }
            }
            // C:compress.c:399-401 — ties pick the lowest tree index.
            var bc: u32 = 999_999_999;
            var bt: usize = 0;
            var t: usize = 0;
            while (t < n_groups) : (t += 1) {
                if (cost[t] < bc) {
                    bc = cost[t];
                    bt = t;
                }
            }
            assert(n_selectors < common.max_selectors);
            tables.selector[n_selectors] = @intCast(bt);
            n_selectors += 1;
            i = group_start;
            while (i <= group_end) : (i += 1) {
                tables.rfreq[bt][mtfv[i]] += 1;
            }
            group_start = group_end + 1;
        }
        assert(n_selectors < 32768);
        assert(n_selectors <= common.max_selectors);
        for (0..n_groups) |t| {
            makeCodeLengths(
                tables.len[t][0..alpha_size],
                tables.rfreq[t][0..alpha_size],
                alpha_size,
            );
        }
    }

    // C:compress.c:456-479 — MTF-code the selector list over 0..nGroups-1.
    var pos: [common.n_groups]u8 = undefined;
    for (0..n_groups) |i| pos[i] = @intCast(i);
    var sel_i: usize = 0;
    while (sel_i < n_selectors) : (sel_i += 1) {
        const ll_i = tables.selector[sel_i];
        var j: usize = 0;
        var tmp = pos[j];
        while (ll_i != tmp) {
            j += 1;
            assert(j < n_groups);
            const tmp2 = tmp;
            tmp = pos[j];
            pos[j] = tmp2;
        }
        pos[0] = tmp;
        tables.selector_mtf[sel_i] = @intCast(j);
    }

    // C:compress.c:481-491 — canonical codes per tree.
    for (0..n_groups) |t| {
        var min_len: u8 = 32;
        var max_len: u8 = 0;
        for (0..alpha_size) |v| {
            const length = tables.len[t][v];
            if (length > max_len) max_len = length;
            if (length < min_len) min_len = length;
        }
        assert(max_len <= max_code_len);
        assert(min_len >= 1);
        assignCodes(
            tables.code[t][0..alpha_size],
            tables.len[t][0..alpha_size],
            min_len,
            max_len,
            alpha_size,
        );
    }

    // C:compress.c:493-516 — the two-level symbol map.
    var in_use16: [16]bool = @splat(false);
    for (0..16) |g| {
        for (0..16) |k| {
            if (in_use[g * 16 + k]) in_use16[g] = true;
        }
    }
    for (0..16) |g| writer.write(1, if (in_use16[g]) 1 else 0);
    for (0..16) |g| {
        if (in_use16[g]) {
            for (0..16) |k| {
                writer.write(1, if (in_use[g * 16 + k]) 1 else 0);
            }
        }
    }

    // C:compress.c:518-525 — nGroups, nSelectors, unary MTF selectors.
    writer.write(3, @intCast(n_groups));
    writer.write(15, @intCast(n_selectors));
    for (0..n_selectors) |i| {
        var j: usize = 0;
        while (j < tables.selector_mtf[i]) : (j += 1) writer.write(1, 1);
        writer.write(1, 0);
    }

    // C:compress.c:528-539 — the delta-coded code-length tables.
    for (0..n_groups) |t| {
        var curr: i32 = tables.len[t][0];
        writer.write(5, @intCast(curr));
        for (0..alpha_size) |i| {
            const target: i32 = tables.len[t][i];
            while (curr < target) {
                writer.write(2, 2); // 10: +1
                curr += 1;
            }
            while (curr > target) {
                writer.write(2, 3); // 11: -1
                curr -= 1;
            }
            writer.write(1, 0);
        }
    }

    // C:compress.c:541-594 — the coded symbols, 50-symbol selector groups.
    var sel_ctr: usize = 0;
    var group_start: usize = 0;
    while (true) {
        if (group_start >= n_mtf) break;
        const group_end: usize = @min(
            group_start + common.group_size - 1,
            @as(usize, n_mtf) - 1,
        );
        const sel: usize = tables.selector[sel_ctr];
        assert(sel < n_groups);
        var i: usize = group_start;
        while (i <= group_end) : (i += 1) {
            const sym: usize = mtfv[i];
            const length: u6 = @intCast(tables.len[sel][sym]);
            const code: u32 = @intCast(tables.code[sel][sym]);
            writer.write(length, code);
        }
        group_start = group_end + 1;
        sel_ctr += 1;
    }
    assert(sel_ctr == n_selectors);
}

// ---------------------------------------------------------------------------
// Tests. Spec: C:huffman.c:63-166 (length builder, code assignment) and
// C:compress.c:37-89, 239-598 (bit writer, sendMTFValues). The expected
// lengths and bytes were read from libbzip2 1.0.8 compiled against the same
// inputs.
// ---------------------------------------------------------------------------

test "encode_huffman: makeCodeLengths matches the reference heap and rescale" {
    // C:huffman.c:63-148 — equal frequencies, a zero frequency (weight 1),
    // and the 26-symbol geometric case whose unconstrained tree exceeds 17
    // bits and triggers the weight rescale loop.
    {
        var lengths: [8]u8 = undefined;
        const freq = [_]i32{ 1, 1, 1, 1, 1 };
        makeCodeLengths(&lengths, &freq, freq.len);
        try testing.expectEqualSlices(u8, &[_]u8{ 3, 3, 2, 2, 2 }, lengths[0..5]);
    }
    {
        var lengths: [8]u8 = undefined;
        const freq = [_]i32{ 1, 1, 0, 3, 1 };
        makeCodeLengths(&lengths, &freq, freq.len);
        try testing.expectEqualSlices(u8, &[_]u8{ 3, 3, 3, 1, 3 }, lengths[0..5]);
    }
    {
        var lengths: [common.max_alpha_size]u8 = undefined;
        var freq: [common.max_alpha_size]i32 = undefined;
        var a: i32 = 1;
        var b: i32 = 1;
        for (0..26) |i| {
            freq[i] = a;
            const next = a + b;
            a = b;
            b = next;
        }
        makeCodeLengths(&lengths, freq[0..26], 26);
        const want = [_]u8{
            13, 13, 13, 13, 12, 12, 11, 11, 10, 10, 9, 9, 8,
            8,  7,  7,  6,  6,  5,  5,  4,  4,  3,  3, 2, 2,
        };
        try testing.expectEqualSlices(u8, &want, lengths[0..26]);
    }
}

test "encode_huffman: assignCodes is canonical length-then-symbol" {
    // C:huffman.c:152-166 — lengths [3,3,2,2,2] assign 00,01,10 to symbols
    // 2..4 and 110,111 to symbols 0..1.
    var codes: [5]i32 = undefined;
    const lengths = [_]u8{ 3, 3, 2, 2, 2 };
    assignCodes(&codes, &lengths, 2, 3, lengths.len);
    try testing.expectEqualSlices(i32, &[_]i32{ 6, 7, 0, 1, 2 }, &codes);
}

test "encode_huffman: BitWriter is MSB-first and pads with zeros" {
    // C:compress.c:37-89 — write a 3-bit value, a 5-bit value, then finish:
    // bits 101 10010 -> bytes 10110010, with a 4-bit tail padded low zeros.
    var out: [8]u8 = undefined;
    var bw: BitWriter = .init(&out);
    bw.write(3, 0b101);
    bw.write(5, 0b10010);
    // The reference flushes only before the next write (bsNEEDW), so eight
    // buffered bits are still pending here.
    try testing.expectEqual(@as(usize, 0), bw.len);
    try testing.expectEqual(@as(i32, 8), bw.live);
    bw.write(4, 0b1010);
    try testing.expectEqual(@as(usize, 1), bw.len);
    try testing.expectEqual(@as(u8, 0b1011_0010), out[0]);
    try testing.expectEqual(@as(i32, 4), bw.live);
    bw.finish();
    try testing.expectEqual(@as(usize, 2), bw.len);
    try testing.expectEqual(@as(u8, 0b1010_0000), out[1]);

    var bw2: BitWriter = .init(&out);
    bw2.writeU32(0x1234_5678);
    try testing.expectEqual(@as(usize, 3), bw2.len);
    bw2.finish();
    try testing.expectEqual(@as(usize, 4), bw2.len);
    try testing.expectEqualSlices(u8, &[_]u8{ 0x12, 0x34, 0x56, 0x78 }, out[0..4]);
}

test "encode_huffman: sendMtfValues matches the reference bytes" {
    // C:compress.c:239-598 — "banana"'s MTF stream [3,0,3,3,1,4], nInUse 3,
    // freqs [1,1,0,3,1], in_use {a,b,n}. libbzip2's sendMTFValues emits
    // 020060024000619818f510 with 6 bits still pending, selector 1, and
    // trees len0=[3,3,2,2,2], len1=[3,3,3,1,3].
    {
        var tables: Tables = undefined;
        var out: [64]u8 = undefined;
        var bw: BitWriter = .init(&out);
        const mtfv = [_]u16{ 3, 0, 3, 3, 1, 4 };
        var freq: [common.max_alpha_size]i32 = @splat(0);
        freq[0] = 1;
        freq[1] = 1;
        freq[3] = 3;
        freq[4] = 1;
        var in_use: [256]bool = @splat(false);
        in_use['a'] = true;
        in_use['b'] = true;
        in_use['n'] = true;
        sendMtfValues(&tables, &mtfv, mtfv.len, 3, &freq, &in_use, &bw);
        const want = [_]u8{
            0x02, 0x00, 0x60, 0x02, 0x40, 0x00, 0x61, 0x98, 0x18, 0xf5, 0x10,
        };
        try testing.expectEqualSlices(u8, &want, out[0..bw.len]);
        try testing.expectEqual(@as(usize, 11), bw.len);
        try testing.expectEqual(@as(i32, 6), bw.live);
        try testing.expectEqual(@as(u8, 1), tables.selector[0]);
        try testing.expectEqualSlices(u8, &[_]u8{ 3, 3, 2, 2, 2 }, tables.len[0][0..5]);
        try testing.expectEqualSlices(u8, &[_]u8{ 3, 3, 3, 1, 3 }, tables.len[1][0..5]);
    }

    // "abababab": MTF [2,0,0,2,0,0,3], nInUse 2, freqs [4,0,2,1];
    // libbzip2 emits 020060004000610054d2 with 9 bits pending.
    {
        var tables: Tables = undefined;
        var out: [64]u8 = undefined;
        var bw: BitWriter = .init(&out);
        const mtfv = [_]u16{ 2, 0, 0, 2, 0, 0, 3 };
        var freq: [common.max_alpha_size]i32 = @splat(0);
        freq[0] = 4;
        freq[2] = 2;
        freq[3] = 1;
        var in_use: [256]bool = @splat(false);
        in_use['a'] = true;
        in_use['b'] = true;
        sendMtfValues(&tables, &mtfv, mtfv.len, 2, &freq, &in_use, &bw);
        const want = [_]u8{
            0x02, 0x00, 0x60, 0x00, 0x40, 0x00, 0x61, 0x00, 0x54, 0xd2,
        };
        try testing.expectEqualSlices(u8, &want, out[0..bw.len]);
        try testing.expectEqual(@as(usize, 10), bw.len);
        try testing.expectEqual(@as(i32, 9), bw.live);
        try testing.expectEqual(@as(u8, 1), tables.selector[0]);
        try testing.expectEqualSlices(u8, &[_]u8{ 2, 2, 2, 2 }, tables.len[0][0..4]);
        try testing.expectEqualSlices(u8, &[_]u8{ 1, 3, 2, 3 }, tables.len[1][0..4]);
    }
}
