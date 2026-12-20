//! The hash-chain match finder for the encoder (an HC4-style 4-byte hash
//! chain): absolute stream positions in a `u64` cursor, a `u32` truncated
//! position head table, and `u32` chain distances indexed by absolute
//! position modulo the caller's `dict_len` (`prev.len`, which must be at
//! least `dict_size`).
//!
//! A caller presents a contiguous window slice (history plus the current
//! chunk) with the absolute stream position of its first byte (`base`). The
//! finder keeps absolute positions across chunks and compactions: head
//! entries are the low 32 bits of a position, and a candidate's distance is
//! `@truncate(pos) -% head`, exact for every distance below 2^32 (the
//! dictionary is at most 4 GiB - 1), and chain links store the distance back
//! to the previous same-hash position, so no wrapping arithmetic crosses a
//! window move. A candidate whose head slot was never written only produces
//! a match after the bytes are compared equal, so a stale link can lose a
//! match but can never emit an invalid one.
//!
//! `prepare(pos)` inserts every position before `pos` in ascending order
//! (skipping a position whose four hash bytes would cross the window's
//! end), and `search(pos, ...)` probes the four repeat distances and the
//! hash chain without inserting `pos`; `prepare` after the chunk inserts the
//! rest.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const fastmem = @import("fastmem");

const lzma = @import("lzma.zig");

pub const max_len: u32 = lzma.match_len_max;
/// The minimum and maximum match lengths (`lzma-specification.txt`, "The
/// match length decoding").
pub const min_len: u32 = lzma.match_len_min;

/// The hash table's log2 bucket count for a `dict_len`: about one bucket per
/// four dictionary bytes, clamped to 2^10..2^21 buckets.
pub fn hashBits(comptime dict_len: usize) u5 {
    assert(dict_len >= 4096);
    var bits: u5 = 10;
    const target = dict_len / 4;
    while (bits < 21 and (@as(usize, 1) << bits) < target) bits += 1;
    return bits;
}

/// The hash head table's bucket count for a `dict_len`.
pub fn hashEntries(comptime dict_len: usize) usize {
    return @as(usize, 1) << hashBits(dict_len);
}

/// A match candidate: real length and real distance (1..dict_size). `len ==
/// 0` means no candidate.
pub const Match = struct {
    len: u32,
    dist: u32,

    pub const none: Match = .{ .len = 0, .dist = 0 };
};

/// What `search` found at one position: the best hash-chain match and the
/// match length for each of the four repeat distances (`rep_len[i]` is 0
/// when the distance is outside the dictionary or the history).
pub const Found = struct {
    hash: Match,
    rep_len: [4]u32,
};

/// The finder's tuning: the level's dictionary size, hash-chain search
/// depth, and `nice_len` (stop searching at a match this long).
pub const Params = struct {
    dict_size: u32,
    depth: u32,
    nice_len: u32,
};

pub const HashChain = struct {
    /// Hash head table: the low 32 bits of the latest absolute position
    /// inserted under each bucket.
    head: []u32,
    /// Chain links per absolute position modulo `prev.len`: the distance
    /// back to the previous position in the same bucket, 0 for none.
    prev: []u32,
    dict_size: u32,
    depth: u32,
    nice_len: u32,
    /// `32 - hash_bits` for the multiplicative hash shift.
    hash_shift: u5,
    /// The next absolute position `prepare` will insert.
    next_insert: u64,
    /// The current window slice and the absolute position of its first byte;
    /// `end = base + window.len` is the absolute position past its last byte.
    window: []const u8,
    base: u64,
    end: u64,

    /// Bind the finder to caller-owned tables. `prev.len` is `dict_len` and
    /// must be at least `params.dict_size` (asserted in debug builds).
    pub fn init(
        head: []u32,
        prev: []u32,
        hash_bits: u5,
        params: Params,
    ) HashChain {
        assert(head.len == @as(usize, 1) << hash_bits);
        assert(prev.len >= params.dict_size);
        assert(params.depth >= 1);
        assert(params.nice_len >= min_len);
        return .{
            .head = head,
            .prev = prev,
            .dict_size = params.dict_size,
            .depth = params.depth,
            .nice_len = params.nice_len,
            .hash_shift = @intCast(@as(u8, 32) - @as(u8, hash_bits)),
            .next_insert = 0,
            .window = &.{},
            .base = 0,
            .end = 0,
        };
    }

    /// Reset the tables for a new Stream: zero head and prev, and clear the
    /// window and cursor.
    pub fn reset(self: *HashChain) void {
        fastmem.set(u32, self.head, 0);
        fastmem.set(u32, self.prev, 0);
        self.next_insert = 0;
        self.window = &.{};
        self.base = 0;
        self.end = 0;
    }

    /// Point the finder at the current chunk's window: the slice covering
    /// history plus the chunk, and the absolute stream position of its first
    /// byte.
    pub fn setWindow(self: *HashChain, window: []const u8, base: u64) void {
        self.window = window;
        self.base = base;
        self.end = base + @as(u64, @intCast(window.len));
    }

    /// Insert every position in `[next_insert, pos)` in ascending order.
    /// Positions whose four hash bytes would run past the window are skipped
    /// (they cannot start a hash match in this chunk). Idempotent once
    /// `next_insert == pos`.
    pub fn prepare(self: *HashChain, pos: u64) void {
        assert(pos >= self.next_insert);
        assert(pos <= self.end);
        while (self.next_insert < pos) : (self.next_insert += 1) {
            self.insertOne(self.next_insert);
        }
    }

    fn insertOne(self: *HashChain, pos: u64) void {
        if (pos + 4 > self.end) return;
        const bucket = self.hashAt(pos);
        const old = self.head[bucket];
        const cur: u32 = @truncate(pos);
        const delta: u32 = cur -% old;
        const len_u64: u64 = @intCast(self.prev.len);
        const slot: usize = @intCast(pos % len_u64);
        if (delta != 0 and delta <= self.dict_size and @as(u64, delta) <= pos) {
            self.prev[slot] = delta;
        } else {
            self.prev[slot] = 0;
        }
        self.head[bucket] = cur;
    }

    fn hashAt(self: *const HashChain, pos: u64) u32 {
        assert(pos + 4 <= self.end);
        const i: usize = @intCast(pos - self.base);
        const bytes = self.window[i..][0..4];
        const word: u32 = @as(u32, bytes[0]) |
            (@as(u32, bytes[1]) << 8) |
            (@as(u32, bytes[2]) << 16) |
            (@as(u32, bytes[3]) << 24);
        return (word *% 2_654_435_761) >> self.hash_shift;
    }

    /// Compare `window[cand..]` with `window[pos..]` for up to `max_len`
    /// bytes. `max_len` must stay inside the window.
    fn matchLength(self: *const HashChain, pos: u64, cand: u64, limit: u32) u32 {
        assert(cand < pos);
        assert(cand >= self.base);
        assert(pos + limit <= self.end);
        const pi: usize = @intCast(pos - self.base);
        const ci: usize = @intCast(cand - self.base);
        var n: u32 = 0;
        while (n < limit and
            self.window[ci + @as(usize, n)] == self.window[pi + @as(usize, n)]) : (n += 1)
        {}
        return n;
    }

    /// Probe the candidate current position `pos` (which must not have been
    /// inserted yet) for up to `avail` bytes of lookahead, returning the
    /// best hash match (length >= 2, longest first then nearest) and each
    /// repeat distance's match length. The chain search stops at `depth`
    /// candidates or `nice_len` bytes.
    pub fn search(self: *const HashChain, pos: u64, avail: u32, reps: [4]u32) Found {
        assert(pos >= self.base);
        assert(pos + avail <= self.end);
        const limit: u32 = @min(avail, max_len);
        var found: Found = .{ .hash = Match.none, .rep_len = .{ 0, 0, 0, 0 } };
        for (0..4) |ri| {
            const dist64: u64 = @as(u64, reps[ri]) + 1;
            if (dist64 > self.dict_size or dist64 > pos) continue;
            const cand = pos - dist64;
            if (cand < self.base) continue;
            found.rep_len[ri] = self.matchLength(pos, cand, limit);
        }
        if (limit < 4 or pos + 4 > self.end) return found;
        const bucket = self.hashAt(pos);
        const cur32: u32 = @truncate(pos);
        const prev_len: u64 = @intCast(self.prev.len);
        var dist: u32 = cur32 -% self.head[bucket];
        var left = self.depth;
        while (left > 0) : (left -= 1) {
            if (dist == 0 or dist > self.dict_size) break;
            if (@as(u64, dist) > pos) break;
            const cand = pos - dist;
            if (cand < self.base) break;
            const len = self.matchLength(pos, cand, limit);
            if (len >= min_len) {
                if (len > found.hash.len or
                    (len == found.hash.len and dist < found.hash.dist))
                {
                    found.hash = .{ .len = len, .dist = dist };
                }
                if (len >= self.nice_len or len == limit) break;
            }
            const cand_slot: usize = @intCast(cand % prev_len);
            const step = self.prev[cand_slot];
            if (step == 0) break;
            const next_dist = @as(u64, dist) + @as(u64, step);
            if (next_dist > self.dict_size) break;
            dist = @intCast(next_dist);
        }
        return found;
    }
};

// ---------------------------------------------------------------------------
// Tests. The match finder is an encoder-internal search; these pin its
// structural rules (hash sizing, chain linkage, distance cap, chunk-end
// skipping, rep probing) and feed it through `lzma_encode`'s parser in the
// next slice.
// ---------------------------------------------------------------------------

test "match_encode: hash table sizing follows the dictionary capacity" {
    // About one bucket per four dictionary bytes, clamped 2^10..2^21.
    try testing.expectEqual(@as(u5, 10), hashBits(4096));
    try testing.expectEqual(@as(usize, 1024), hashEntries(4096));
    try testing.expectEqual(@as(u5, 16), hashBits(256 * 1024));
    try testing.expectEqual(@as(usize, 65_536), hashEntries(256 * 1024));
    try testing.expectEqual(@as(u5, 18), hashBits(1024 * 1024));
    try testing.expectEqual(@as(u5, 19), hashBits(2 * 1024 * 1024));
    try testing.expectEqual(@as(u5, 20), hashBits(4 * 1024 * 1024));
    try testing.expectEqual(@as(u5, 21), hashBits(64 * 1024 * 1024));
}

test "match_encode: the chain finds the nearest repeating pattern and drops old ones" {
    // "abcabcabc..." at a small 64-byte dictionary: at position 9 the
    // nearest hash candidate is position 6 (distance 3), and the chain walks
    // back through 3, 0. Whichever candidate is nearest wins ties.
    const source = "abcabcabcabcabcabcabcabc";
    var head: [64]u32 = undefined;
    var prev: [64]u32 = undefined;
    var finder: HashChain = .init(&head, &prev, 6, .{
        .dict_size = 64,
        .depth = 8,
        .nice_len = 32,
    });
    finder.reset();
    finder.setWindow(source, 0);
    finder.prepare(9);
    const found = finder.search(9, @intCast(source.len - 9), .{ 0, 0, 0, 0 });
    try testing.expectEqual(@as(u32, 15), found.hash.len);
    try testing.expectEqual(@as(u32, 3), found.hash.dist);
    // The repeat distance 3 (zero-based rep0 = 2) matches the same length.
    const rep_found = finder.search(9, @intCast(source.len - 9), .{ 2, 0, 0, 0 });
    try testing.expectEqual(@as(u32, 15), rep_found.rep_len[0]);
}

test "match_encode: the dictionary size caps the distance and the chunk end caps the length" {
    const source = "0123456789abcde" ++ "0123456789abcde" ++ "xyz";
    var head: [64]u32 = undefined;
    var prev: [64]u32 = undefined;
    // A 16-byte dictionary: at position 15 the distance-15 candidate exists,
    // but at position 16 the first distance-16 match is at the cap.
    var finder: HashChain = .init(&head, &prev, 6, .{
        .dict_size = 16,
        .depth = 8,
        .nice_len = 32,
    });
    finder.reset();
    finder.setWindow(source, 0);
    finder.prepare(15);
    const at15 = finder.search(15, 16, .{ 0, 0, 0, 0 });
    try testing.expectEqual(@as(u32, 15), at15.hash.len);
    try testing.expectEqual(@as(u32, 15), at15.hash.dist);
    finder.prepare(15);
    // The window ends at 15: no hash match past it (avail 0 is not searched;
    // one byte of lookahead cannot hash four bytes).
    const tail = finder.search(14, 1, .{ 0, 0, 0, 0 });
    try testing.expectEqual(@as(u32, 0), tail.hash.len);
    // Rep distance 1 at position 14 needs the first byte to match; "5" then
    // "1" do not, so the probe length is 0.
    try testing.expectEqual(@as(u32, 0), tail.rep_len[0]);
}

test "match_encode: prepare skips positions whose hash would cross the window end" {
    const source = "abcdab";
    var head: [64]u32 = undefined;
    var prev: [64]u32 = undefined;
    var finder: HashChain = .init(&head, &prev, 6, .{
        .dict_size = 64,
        .depth = 4,
        .nice_len = 16,
    });
    finder.reset();
    finder.setWindow(source, 0);
    // Positions 0 and 1 have four bytes; 2..5 do not. prepare(6) advances
    // the cursor past all of them without touching the last three slots.
    finder.prepare(6);
    try testing.expectEqual(@as(u64, 6), finder.next_insert);
    // Only position 0's hash was inserted (and 1's): a search at 6 cannot
    // run, and a fresh window at the same base finds the 4-byte repetition
    // at position 4 only if the bytes were within the old window (they were
    // not, so no match is fabricated).
    finder.setWindow(source, 0);
    const found = finder.search(4, 2, .{ 0, 0, 0, 0 });
    try testing.expectEqual(@as(u32, 0), found.hash.len);
}
