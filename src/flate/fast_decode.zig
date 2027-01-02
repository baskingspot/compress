//! Whole Huffman symbols from buffered input (RFC 1951 §3.2.5-§3.2.7).
//! The slice decoder and Reader resume at the next symbol when either buffer runs short.

const std = @import("std");
const assert = std.debug.assert;

const fastmem = @import("fastmem");

const readInt = @import("common.zig").readInt;
const decode = @import("decode.zig");
const fast = decode.fast;

// One refill past the initial load. A batch can emit three literals, a maximum
// match and, in the Reader window only, the rest of a 16-byte store.
const input_len_min = 16;
const output_len_min = decode.max_match_len + 16 + 8;

pub fn ready(input_len: usize, room: usize) bool {
    return input_len >= input_len_min and room >= output_len_min;
}

pub const Output = enum { window, target };
pub const Result = struct {
    /// Bit position relative to the start of source, including the initial offset.
    used_bits: u64,
    out_pos: usize,
    end_of_block: bool,
};

/// Decode from `source` at `offset` into `target` at `start`. Stop between symbols.
/// `ready` must hold. For a Reader window, `history` is the total output so far,
/// including any preset dictionary. For a caller's target it is the separate dictionary.
pub fn symbols(
    comptime output: Output,
    source: []const u8,
    offset: u3,
    target: []u8,
    start: usize,
    literal: *const decode.LitDecoder,
    distance: *const decode.DistDecoder,
    history: if (output == .window) u64 else []const u8,
) error{ InvalidCode, InvalidMatch }!Result {
    assert(ready(source.len, target.len - start));
    const reach: u64 = if (output == .window) history -% start else history.len;
    const in_last = @intFromPtr(source.ptr) + source.len - 8;
    const out_last = target.len - output_len_min;
    var bits: Bits = .init(source, offset);
    var end = start;
    var ended = false;
    while (@intFromPtr(bits.next) <= in_last and end <= out_last) {
        bits.refill();
        var entry = bits.literals(literal, target, &end) orelse continue;
        // A 15-bit length code, 5 extra bits, a 15-bit distance code and 13
        // extra bits. A refill preserves the primary lookup's low bits.
        if (bits.count < 48) {
            if (@intFromPtr(bits.next) > in_last) break;
            bits.refill();
        }
        if (entry & fast.exceptional(.literal_length) != 0) {
            if (entry & 0xF == 0) {
                const res = literal.resolve(bits.value) orelse return error.InvalidCode;
                entry = fast.entry(.literal_length, res.symbol, @intCast(res.len));
                if (entry & fast.literal != 0) {
                    bits.drop(res.len);
                    target[end] = @truncate(res.symbol);
                    end += 1;
                    continue;
                }
            }
            if (entry & fast.exceptional(.literal_length) != 0) {
                // §3.2.6: reject reserved symbols 286-287 and invalid slots.
                if ((entry >> 4) & 0xFFF != 256) return error.InvalidCode;
                bits.drop(@intCast(entry & 0xF));
                ended = true;
                break;
            }
        }
        const pair = try bits.match(entry, distance);
        // §3.2.3: no distance before the start of the history.
        if (pair.distance > reach +% end) return error.InvalidMatch;
        if (output == .window) {
            copyWindow(target, end, pair.distance, pair.len);
        } else {
            // The next code can end the stream. Never write past this match.
            decode.copyMatchHistory(target, end, pair.distance, pair.len, history);
        }
        end += pair.len;
    }
    const loaded: u64 = @intFromPtr(bits.next) - @intFromPtr(source.ptr);
    return .{ .used_bits = loaded * 8 - bits.count, .out_pos = end, .end_of_block = ended };
}

const Bits = struct {
    value: u64,
    count: u32,
    // First byte not yet counted in value. Each refill requires eight bytes here.
    next: [*]const u8,

    fn init(source: []const u8, offset: u3) Bits {
        return .{
            .value = readInt(u64, source[0..8]) >> offset,
            .count = 56 - @as(u32, offset),
            .next = source.ptr + 7,
        };
    }

    // Bits above count are zero or the next input bits. The overlapping load
    // fills the register to at least 56 bits without a variable-width read.
    inline fn refill(b: *Bits) void {
        b.value |= readInt(u64, b.next[0..8]) << @truncate(b.count);
        b.next += (63 - b.count) >> 3;
        b.count |= 56;
    }

    inline fn drop(b: *Bits, n: u6) void {
        b.value >>= n;
        b.count -= n;
    }

    // Return the first non-literal entry, or null after four literals. Three
    // primary codes cost at most 33 bits, so the fourth lookup still has 23.
    inline fn literals(b: *Bits, table: *const decode.LitDecoder, target: []u8, end: *usize) ?u32 {
        inline for (0..4) |_| {
            const entry = table.lookup[@intCast(b.value & decode.LitDecoder.mask)];
            if (entry & fast.literal == 0) return entry;
            b.drop(@intCast(entry & 0xF));
            target[end.*] = @truncate(entry >> 4);
            end.* += 1;
        }
        return null;
    }

    const Match = struct { len: usize, distance: usize };

    inline fn match(
        b: *Bits,
        entry: u32,
        table: *const decode.DistDecoder,
    ) error{InvalidCode}!Match {
        const len_total: u6 = @intCast((entry >> 16) & 0x1F);
        const len_extra: u32 = @truncate(low(b.value, len_total) >> @intCast(entry & 0xF));
        const len = (entry >> 21) + len_extra;
        b.drop(len_total);
        var d = table.lookup[@intCast(b.value & decode.DistDecoder.mask)];
        if (d & fast.exceptional(.distance) != 0) {
            const res = table.resolve(b.value) orelse return error.InvalidCode;
            // §3.2.6: distance codes 30-31 never occur.
            if (res.symbol > 29) return error.InvalidCode;
            d = fast.entry(.distance, res.symbol, @intCast(res.len));
        }
        const dist_total: u6 = @intCast((d >> 9) & 0x1F);
        const dist_extra: u32 = @truncate(low(b.value, dist_total) >> @intCast(d & 0xF));
        const distance = ((d >> 16) & 0x7FFF) + dist_extra;
        b.drop(dist_total);
        return .{ .len = len, .distance = distance };
    }
};

inline fn low(bits: u64, n: u6) u64 {
    return bits & ((@as(u64, 1) << n) - 1);
}

// Only the Reader owns the free space past a match. Each chunk's source
// ends at or before its destination, even for an overlapping match.
inline fn copyWindow(target: []u8, end: usize, distance: usize, len: usize) void {
    assert(distance <= end);
    if (distance >= 16) {
        var i: usize = 0;
        while (i < len) : (i += 16) {
            fastmem.copy(u8, target[end + i ..][0..16], target[end + i - distance ..][0..16]);
        }
    } else if (distance >= 8) {
        var i: usize = 0;
        while (i < len) : (i += 8) {
            fastmem.copy(u8, target[end + i ..][0..8], target[end + i - distance ..][0..8]);
        }
    } else {
        decode.copyMatch(target, end, distance, len);
    }
}
