//! The raw-block encoders behind `encode.compressBlock*`. Private to the lz4
//! codec (not re-exported by `src/lz4/root.zig`): the public surface is
//! `encode.zig`, and `Writer.zig` shares the state type to keep its scratch in
//! the caller's buffer.
//!
//! Level 1 follows pierrec/lz4's fast finder over a logical source view: with
//! no history the view is the source slice directly; with linked history the
//! view is the last 64 KiB of history followed by the source, so candidate
//! positions reach into history without a copy. The history positions seed
//! the hash table before the scan.
//!
//! Format: docs/specs/lz4-block-format.md, "Compressed block format".

const std = @import("std");
const assert = std.debug.assert;
const math = std.math;
const testing = std.testing;

const fastmem = @import("fastmem");

const common = @import("common.zig");
const readInt = common.readInt;
const writeInt = common.writeInt;
const hc = @import("hc.zig");
const source_view = @import("source.zig");
const DirectView = source_view.DirectView;
const HistoryView = source_view.HistoryView;

/// Largest input a block encoder accepts (the reference LZ4 maximum).
pub const max_block_size: usize = 0x7E00_0000;

/// The format's match window. Offset 65,536 cannot be encoded.
pub const window_size: usize = source_view.window_size;
const window_mask: usize = window_size - 1;

const table_bits = 16;
const table_size: usize = 1 << table_bits;
const HashTable = [table_size]u16;
const Occupancy = [table_size / 32]u32;

const min_non_literal_block_size: usize = 14;
const last_literals: usize = 5;
const match_find_margin: usize = 12;
const min_match: usize = 4;

/// Six-byte hash multiplier, shared with pierrec/lz4's fast block encoder.
const prime6bytes: u64 = 227718039650203;

/// The fast finder's state: a 64-Ki-position table and its 8-KiB occupancy
/// bitmap. Only the bitmap needs clearing between blocks.
pub const FastState = struct {
    table: HashTable,
    occupied: Occupancy,
};

/// The encoder scratch a block call or frame buffer owns. A union: no level
/// uses the fast tables and the HC state at the same time.
pub const EncodeState = union(enum) {
    fast: FastState,
    hc: hc.HcState,
};

/// Which block strategy a level selects.
pub const Strategy = enum { fast, lz4mid, hash_chain, optimal };

/// The parameters for one block encode.
pub const Params = struct {
    strategy: Strategy,
    searches: i32,
    pattern_analysis: bool,
    sufficient_len: i32,
    full_update: bool,
};

/// Map a numeric liblz4 frame/CLI level to its block strategy parameters.
pub fn paramsForLevel(level: u8) Params {
    return switch (level) {
        1 => .{
            .strategy = .fast,
            .searches = 0,
            .pattern_analysis = false,
            .sufficient_len = 0,
            .full_update = false,
        },
        2 => .{
            .strategy = .lz4mid,
            .searches = 0,
            .pattern_analysis = false,
            .sufficient_len = 0,
            .full_update = false,
        },
        3 => .{
            .strategy = .hash_chain,
            .searches = 4,
            .pattern_analysis = false,
            .sufficient_len = 0,
            .full_update = false,
        },
        4 => .{
            .strategy = .hash_chain,
            .searches = 8,
            .pattern_analysis = false,
            .sufficient_len = 0,
            .full_update = false,
        },
        5 => .{
            .strategy = .hash_chain,
            .searches = 16,
            .pattern_analysis = false,
            .sufficient_len = 0,
            .full_update = false,
        },
        6 => .{
            .strategy = .hash_chain,
            .searches = 32,
            .pattern_analysis = false,
            .sufficient_len = 0,
            .full_update = false,
        },
        7 => .{
            .strategy = .hash_chain,
            .searches = 64,
            .pattern_analysis = false,
            .sufficient_len = 0,
            .full_update = false,
        },
        8 => .{
            .strategy = .hash_chain,
            .searches = 128,
            .pattern_analysis = false,
            .sufficient_len = 0,
            .full_update = false,
        },
        9 => .{
            .strategy = .hash_chain,
            .searches = 256,
            .pattern_analysis = true,
            .sufficient_len = 0,
            .full_update = false,
        },
        10 => .{
            .strategy = .optimal,
            .searches = 96,
            .pattern_analysis = true,
            .sufficient_len = 64,
            .full_update = false,
        },
        11 => .{
            .strategy = .optimal,
            .searches = 512,
            .pattern_analysis = true,
            .sufficient_len = 128,
            .full_update = false,
        },
        12 => .{
            .strategy = .optimal,
            .searches = 16384,
            .pattern_analysis = true,
            .sufficient_len = 4096,
            .full_update = true,
        },
        else => unreachable,
    };
}

/// Hash the low six bytes of `word` into a position-table index.
inline fn hash6(word: u64) usize {
    return @intCast((word << 16) *% prime6bytes >> 48);
}

/// Resolve a table entry against the current 64 KiB segment. An entry whose
/// reconstructed position reaches the cursor belongs to the previous segment.
/// Null means the reconstruction reaches before the start of the view.
inline fn getCandidate(
    table: *const HashTable,
    occupied: *const Occupancy,
    hash: usize,
    position: usize,
) ?usize {
    const bit: u32 = @as(u32, 1) << @intCast(hash & 31);
    const low: usize = if (occupied[hash / 32] & bit != 0) table[hash] else 0;
    var candidate = (position & ~window_mask) + low;
    if (candidate >= position) {
        if (candidate < window_size) return null;
        candidate -= window_size;
    }
    return candidate;
}

inline fn putPosition(
    table: *HashTable,
    occupied: *Occupancy,
    hash: usize,
    position: usize,
) void {
    table[hash] = @truncate(position);
    occupied[hash / 32] |= @as(u32, 1) << @intCast(hash & 31);
}

/// A candidate is useful only inside the encodable window and with four equal
/// bytes. Hash collisions and stale segments fail the same comparison.
inline fn matches4(
    comptime View: type,
    view: View,
    position: usize,
    candidate: usize,
    word: u32,
) bool {
    if (candidate >= position) return false;
    if (position - candidate >= window_size) return false;
    return view.load32(candidate) == word;
}

/// The extension-byte count for a token field. A field of 15 always has a
/// final extension byte, including zero when the total is exactly 15.
inline fn extensionSize(length: usize) usize {
    return if (length < 15) 0 else (length - 15) / 255 + 1;
}

/// Write the extension bytes for a token field of 15. The caller reserves
/// `extensionSize(length)` bytes.
fn writeExtendedLength(target: []u8, length: usize) usize {
    assert(length >= 15);
    var remaining = length - 15;
    var written: usize = 0;
    while (remaining >= 255) : (remaining -= 255) {
        target[written] = 255;
        written += 1;
    }
    target[written] = @intCast(remaining);
    return written + 1;
}

/// Write one literal-and-match sequence. The single size check keeps the hot
/// emission path free of per-byte capacity branches.
fn emitSequence(
    target: []u8,
    literals: []const u8,
    offset: usize,
    match_len: usize,
) error{BufferTooSmall}!usize {
    assert(offset > 0);
    assert(offset < window_size);
    assert(match_len >= min_match);
    const match_code = match_len - min_match;
    const sequence_len = 1 + extensionSize(literals.len) + literals.len + 2 +
        extensionSize(match_code);
    if (sequence_len > target.len) return error.BufferTooSmall;

    target[0] = @as(u8, @intCast(@min(literals.len, 15))) << 4 |
        @as(u8, @intCast(@min(match_code, 15)));
    var written: usize = 1;
    if (literals.len >= 15) written += writeExtendedLength(target[written..], literals.len);
    fastmem.copy(u8, target[written..][0..literals.len], literals);
    written += literals.len;
    writeInt(u16, target[written..][0..2], @intCast(offset));
    written += 2;
    if (match_code >= 15) written += writeExtendedLength(target[written..], match_code);
    return written;
}

/// Write the mandatory final literal-only sequence. Its low token bits are 0.
fn emitLastLiterals(target: []u8, literals: []const u8) error{BufferTooSmall}!usize {
    const block_len = 1 + extensionSize(literals.len) + literals.len;
    if (block_len > target.len) return error.BufferTooSmall;

    target[0] = @as(u8, @intCast(@min(literals.len, 15))) << 4;
    var written: usize = 1;
    if (literals.len >= 15) written += writeExtendedLength(target[written..], literals.len);
    fastmem.copy(u8, target[written..][0..literals.len], literals);
    return written + literals.len;
}

/// The fast level-1 finder over a source view. Level-1 bytes are unchanged
/// from the pre-frame encoder when the view is direct (history empty).
fn compressFast(
    comptime View: type,
    view: View,
    target: []u8,
    state: *FastState,
) error{BufferTooSmall}!usize {
    const block_start = view.blockStart();
    const source_len = view.sourceLen();
    if (source_len < min_non_literal_block_size) {
        return emitLastLiterals(target, view.sourceSlice());
    }

    const table = &state.table;
    const occupied = &state.occupied;
    fastmem.set(u32, occupied, 0);
    view.seed(table, occupied);

    // The scan probes s, s+1, and s+2. Reserve those two positions so the
    // latest possible match starts exactly 12 bytes before the input's end.
    const scan_limit = view.totalLen() - match_find_margin - 2;
    const match_limit = view.totalLen() - last_literals;
    var written: usize = 0;
    var next_emit: usize = block_start;
    var s: usize = block_start;

    // The three-hash scan stays here because its labeled exits own the cursor,
    // the candidate, and the literal anchor. Pure loads and table access sit in
    // helpers. This is the same control-flow split as snappy's encodeBlock.
    outer: while (s <= scan_limit) {
        const current = view.load64(s);
        const h0 = hash6(current);
        const h1 = hash6(current >> 8);
        const candidate0 = getCandidate(table, occupied, h0, s);
        const candidate1 = getCandidate(table, occupied, h1, s + 1);
        putPosition(table, occupied, h0, s);
        putPosition(table, occupied, h1, s + 1);

        var candidate = candidate0 orelse 0;
        var found = candidate0 != null and
            matches4(View, view, s, candidate, @truncate(current));
        if (!found) {
            const h2 = hash6(current >> 16);
            const candidate2 = getCandidate(table, occupied, h2, s + 2);

            s += 1;
            candidate = candidate1 orelse 0;
            found = candidate1 != null and
                matches4(View, view, s, candidate, @truncate(current >> 8));
            if (!found) {
                s += 1;
                candidate = candidate2 orelse 0;
                putPosition(table, occupied, h2, s);
                found = candidate2 != null and
                    matches4(View, view, s, candidate, @truncate(current >> 16));
                if (!found) {
                    // Stride past incompressible regions. The first 128 bytes
                    // after a match are still visited at the dense cadence.
                    s += 2 + ((s - next_emit) >> 7);
                    continue :outer;
                }
            }
        }

        // Extend over literals already passed, then eight bytes at a time up
        // to the five trailing literals required by the format.
        while (candidate > 0 and s > next_emit and
            view.byte(candidate - 1) == view.byte(s - 1))
        {
            candidate -= 1;
            s -= 1;
        }
        const match_start = s;
        const offset = match_start - candidate;
        s += min_match;
        candidate += min_match;
        while (s + 8 <= match_limit) {
            const difference = view.load64(s) ^ view.load64(candidate);
            if (difference != 0) {
                const common_len = @ctz(difference) >> 3;
                s += common_len;
                candidate += common_len;
                break;
            }
            s += 8;
            candidate += 8;
        }
        while (s < match_limit and view.byte(s) == view.byte(candidate)) {
            s += 1;
            candidate += 1;
        }

        const literals = view.sourceSlice()[next_emit - block_start .. match_start - block_start];
        written += try emitSequence(
            target[written..],
            literals,
            offset,
            s - match_start,
        );
        next_emit = s;
        if (s > scan_limit) break :outer;

        // A match at the match end can become the next sequence with no
        // literals. Inserting two bytes before it catches overlapping phrases.
        putPosition(table, occupied, hash6(view.load64(s - 2)), s - 2);
    }

    const tail = view.sourceSlice()[next_emit - block_start ..];
    written += try emitLastLiterals(target[written..], tail);
    return written;
}

fn compressWithView(
    comptime View: type,
    view: View,
    target: []u8,
    params: Params,
    state: *EncodeState,
) error{BufferTooSmall}!usize {
    const bound = view.sourceLen() + view.sourceLen() / 255 + 16;
    const limited = target.len < bound;
    switch (params.strategy) {
        .fast => {
            state.* = .{ .fast = undefined };
            return compressFast(View, view, target, &state.fast);
        },
        .lz4mid => {
            state.* = .{ .hc = undefined };
            return hc.compressMid(View, view, target, limited, &state.hc);
        },
        .hash_chain => {
            state.* = .{ .hc = undefined };
            return hc.compressChain(
                View,
                view,
                target,
                params.searches,
                params.pattern_analysis,
                limited,
                &state.hc,
            );
        },
        .optimal => {
            state.* = .{ .hc = undefined };
            return hc.compressOptimal(
                View,
                view,
                target,
                params.searches,
                @intCast(params.sufficient_len),
                params.full_update,
                limited,
                &state.hc,
            );
        },
    }
}

/// Compress one raw block at the strategy in `params` into `target`, using
/// `history` as linked-block history and `state` as scratch. Returns
/// `error.BufferTooSmall` when `target` cannot hold the result or when the
/// limited-output checks fail. `source.len` must be at most `max_block_size`
/// (asserted).
pub fn compressBlock(
    source: []const u8,
    target: []u8,
    history: []const u8,
    params: Params,
    state: *EncodeState,
) error{BufferTooSmall}!usize {
    assert(source.len <= max_block_size);
    if (history.len == 0) {
        const direct: DirectView = .{ .source = source };
        return compressWithView(DirectView, direct, target, params, state);
    }
    const view: HistoryView = .{ .history = source_view.historyTail(history), .source = source };
    return compressWithView(HistoryView, view, target, params, state);
}

test "block encode: history is capped to the last 64 KiB" {
    const gpa = testing.allocator;
    const history = try gpa.alloc(u8, window_size + 16);
    defer gpa.free(history);
    var i: usize = 0;
    while (i < history.len) : (i += 1) history[i] = @truncate(i);
    const capped = source_view.historyTail(history);
    try testing.expectEqual(window_size, capped.len);
    try testing.expectEqual(history[16], capped[0]);
}
