//! Logical source views for the block encoders: a direct source slice, or
//! linked history followed by the current block without copying. Positions in
//! a view are virtual: 0 is the start of history (or the source when history
//! is empty) and the current block starts at `blockStart()`.

const fastmem = @import("fastmem");

const common = @import("common.zig");
const readInt = common.readInt;

/// The format's match window. Offset 65,536 cannot be encoded.
pub const window_size: usize = 1 << 16;

/// Cap `history` to the format's 64 KiB window.
pub inline fn historyTail(history: []const u8) []const u8 {
    if (history.len <= window_size) return history;
    return history[history.len - window_size ..];
}

/// A direct source view: virtual position equals block position.
pub const DirectView = struct {
    source: []const u8,

    pub inline fn blockStart(self: DirectView) usize {
        _ = self;
        return 0;
    }
    pub inline fn sourceLen(self: DirectView) usize {
        return self.source.len;
    }
    pub inline fn totalLen(self: DirectView) usize {
        return self.source.len;
    }
    pub inline fn historyLen(self: DirectView) usize {
        _ = self;
        return 0;
    }
    pub inline fn sourceSlice(self: DirectView) []const u8 {
        return self.source;
    }
    pub inline fn load64(self: DirectView, position: usize) u64 {
        return readInt(u64, self.source[position..][0..8]);
    }
    pub inline fn load32(self: DirectView, position: usize) u32 {
        return readInt(u32, self.source[position..][0..4]);
    }
    pub inline fn load16(self: DirectView, position: usize) u16 {
        return readInt(u16, self.source[position..][0..2]);
    }
    pub inline fn byte(self: DirectView, position: usize) u8 {
        return self.source[position];
    }
    pub inline fn seed(
        self: DirectView,
        table: *[1 << 16]u16,
        occupied: *[(1 << 16) / 32]u32,
    ) void {
        _ = self;
        _ = table;
        _ = occupied;
    }
};

/// A linked history view: virtual positions `0..history.len` are history and
/// the current block begins at `history.len`.
pub const HistoryView = struct {
    history: []const u8,
    source: []const u8,

    pub inline fn blockStart(self: HistoryView) usize {
        return self.history.len;
    }
    pub inline fn sourceLen(self: HistoryView) usize {
        return self.source.len;
    }
    pub inline fn totalLen(self: HistoryView) usize {
        return self.history.len + self.source.len;
    }
    pub inline fn historyLen(self: HistoryView) usize {
        return self.history.len;
    }
    pub inline fn sourceSlice(self: HistoryView) []const u8 {
        return self.source;
    }
    pub inline fn byte(self: HistoryView, position: usize) u8 {
        if (position < self.history.len) return self.history[position];
        return self.source[position - self.history.len];
    }
    pub inline fn load16(self: HistoryView, position: usize) u16 {
        const h = self.history.len;
        if (position + 2 <= h) return readInt(u16, self.history[position..][0..2]);
        if (position >= h) return readInt(u16, self.source[position - h ..][0..2]);
        var bytes: [2]u8 = undefined;
        for (0..2) |i| bytes[i] = self.byte(position + i);
        return readInt(u16, &bytes);
    }
    pub inline fn load32(self: HistoryView, position: usize) u32 {
        const h = self.history.len;
        if (position + 4 <= h) return readInt(u32, self.history[position..][0..4]);
        if (position >= h) return readInt(u32, self.source[position - h ..][0..4]);
        var bytes: [4]u8 = undefined;
        for (0..4) |i| bytes[i] = self.byte(position + i);
        return readInt(u32, &bytes);
    }
    pub inline fn load64(self: HistoryView, position: usize) u64 {
        const h = self.history.len;
        if (position + 8 <= h) return readInt(u64, self.history[position..][0..8]);
        if (position >= h) return readInt(u64, self.source[position - h ..][0..8]);
        var bytes: [8]u8 = undefined;
        for (0..8) |i| bytes[i] = self.byte(position + i);
        return readInt(u64, &bytes);
    }
    pub inline fn seed(
        self: HistoryView,
        table: *[1 << 16]u16,
        occupied: *[(1 << 16) / 32]u32,
    ) void {
        // The caller only reaches the scan when source.len >= 14, so every
        // history position has eight combined bytes available to hash.
        var index: usize = 0;
        while (index < self.history.len) : (index += 1) {
            const hash: usize = @intCast(
                (self.load64(index) << 16) *% 227718039650203 >> 48,
            );
            table[hash] = @truncate(index);
            occupied[hash / 32] |= @as(u32, 1) << @intCast(hash & 31);
        }
    }
};

/// Append `bytes` to the kept 64 KiB history in `history`, dropping the
/// oldest bytes when the total exceeds the buffer. `history_len` tracks how
/// many of `history` are in use (0..history.len). `bytes` must not overlap
/// `history`.
pub fn updateHistory(history: []u8, history_len: *usize, bytes: []const u8) void {
    const cap = history.len;
    if (bytes.len >= cap) {
        if (cap > 0) {
            fastmem.copy(u8, history[0..cap], bytes[bytes.len - cap ..]);
        }
        history_len.* = cap;
        return;
    }
    const old = history_len.*;
    const total = old + bytes.len;
    if (total <= cap) {
        fastmem.copy(u8, history[old..][0..bytes.len], bytes);
        history_len.* = total;
        return;
    }
    const drop = total - cap;
    const keep = old - drop;
    if (keep > 0) {
        fastmem.move(u8, history[0..keep], history[drop..old]);
    }
    fastmem.copy(u8, history[keep..][0..bytes.len], bytes);
    history_len.* = cap;
}
