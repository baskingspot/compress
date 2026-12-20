//! The inverse Burrows-Wheeler transform tables and walk setup
//! (`C:decompress.c:500-522,565-580`; T §2.2.1.2, §2.2.3.1).
//!
//! libbzip2's fast decoder keeps one `u32` per block symbol in `tt`: the low
//! 8 bits are a last-column byte, and after `setup` the high 24 bits are the
//! next row's index. `setup` turns the decoded last column into that link
//! table (`cftab` is the cumulative byte count; the `F`-column positions
//! receive the matching `L`-column index) and computes the first walk
//! position from `origPtr`. `readSymbol` then walks one link per output
//! symbol, bounded by the block's symbol count.
//!
//! The walk is deliberately the reference's: a hand-built stream whose BWT is
//! not a permutation still decodes exactly `nblock` bytes (T11, dsnet
//! `NonReversibleBWT`); no bijectivity check is added.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const Buffer = @import("buffer.zig").Buffer;

/// The inverse-BWT refusal. Composed with the block layer's errors.
pub const Error = error{
    /// `C:decompress.c:501-522,565-580` — an `unzftab`/`cftab` entry is out
    /// of range or descending, or the walk pointer leaves `0..nblock`.
    BadBwt,
};

/// `C:decompress.c:500-522,565-580` — build `cftab` and the `tt` links from
/// the decoded last column (`buffer.tt[0..nblock]`) and `unzftab`, check the
/// reference's bounds, and set `state.t_pos` to the first walk position.
///
/// Preconditions: `state.nblock` is the decoded symbol count (>= 1),
/// `state.orig_ptr < state.nblock`, `buffer.unzftab` counts the symbols in
/// `buffer.tt[0..nblock]`, and the low byte of each `tt[0..nblock]` is that
/// symbol.
pub fn setup(buffer: *Buffer) Error!void {
    const state = &buffer.state;
    const nblock = state.nblock;
    assert(nblock >= 1);
    assert(state.orig_ptr < nblock);

    // C:decompress.c:501-503 — check unzftab entries in range.
    for (buffer.unzftab) |count| {
        if (count > nblock) return error.BadBwt;
    }

    // C:decompress.c:505-510 — the cumulative counts.
    buffer.cftab[0] = 0;
    for (1..257) |i| buffer.cftab[i] = buffer.unzftab[i - 1];
    for (1..257) |i| buffer.cftab[i] += buffer.cftab[i - 1];

    // C:decompress.c:512-519 — cftab in range and non-descending.
    for (buffer.cftab) |count| {
        if (count > nblock) return error.BadBwt;
    }
    for (1..257) |i| {
        if (buffer.cftab[i - 1] > buffer.cftab[i]) return error.BadBwt;
    }

    // C:decompress.c:565-571 — compute T^(-1): the low byte stays the
    // last-column byte, the high 24 bits take the row index.
    var i: u32 = 0;
    while (i < nblock) : (i += 1) {
        const byte: u8 = @truncate(buffer.tt[i]);
        const slot = buffer.cftab[byte];
        if (slot >= nblock) return error.BadBwt;
        buffer.tt[slot] |= i << 8;
        buffer.cftab[byte] = slot + 1;
    }

    // C:decompress.c:573-574 — the first walk position is the high half of
    // the origin row'.
    const start = buffer.tt[state.orig_ptr] >> 8;
    if (start >= nblock) return error.BadBwt;
    state.t_pos = start;
}

/// `C:bzlib_private.h:444-449` (`BZ_GET_FAST`) — take the next symbol in
/// the walk: the byte at `t_pos`, then `t_pos` advances through the link's
/// high 24 bits. The caller counts the symbols and calls this at most
/// `nblock` times; the `t_pos` bound is the reference's check tightened from
/// `100000*level` to `nblock` (T11).
pub fn readSymbol(buffer: *Buffer) Error!u8 {
    const state = &buffer.state;
    if (state.nblock_used >= state.nblock) return error.BadBwt;
    if (state.t_pos >= state.nblock) return error.BadBwt;
    const link = buffer.tt[state.t_pos];
    const byte: u8 = @truncate(link);
    state.t_pos = link >> 8;
    state.nblock_used += 1;
    return byte;
}

test "bwt: the reference's inverse walk recovers the original order" {
    // C:decompress.c:565-580; T §2.2.1.2 — the rotated word "banana" has
    // last column "annb aa"; the smallest rotation starts at row 3 (origPtr
    // from a real stream is the row of the original string). Here the last
    // column is built from the sorted rotations of "banana".
    var buffer: Buffer = undefined;
    const last_column = [_]u8{ 'n', 'n', 'b', 'a', 'a', 'a' };
    // Sorted rotations of "banana": abanan, anaban, ananab, banana, nabana,
    // nanaba. Row 3 is "banana" (origPtr 3); last column is a,n,n,b,a,a.
    for (last_column, 0..) |byte, i| buffer.tt[i] = byte;
    buffer.state.nblock = 6;
    buffer.state.orig_ptr = 3;
    buffer.state.nblock_used = 0;
    for (0..256) |byte| buffer.unzftab[byte] = 0;
    for (last_column) |byte| buffer.unzftab[byte] += 1;

    try setup(&buffer);
    var out: [6]u8 = undefined;
    for (&out) |*slot| slot.* = try readSymbol(&buffer);
    // The walk from origPtr 3 emits the original word "banana".
    try testing.expectEqualStrings("banana", &out);
    try testing.expectEqual(@as(u32, 6), buffer.state.nblock_used);
}
