//! The q5+ literal context-modeling decision (RFC 7932 §7.1): the static
//! 1/2/3/13-context maps the reference chooses per meta-block, the UTF-8
//! byte-prefix bigram sampler, and the 5-bit complexity test.
//!
//! Ported from google/brotli v1.2.1 `c/enc/encode.c` (`EstimateEntropy`,
//! `ChooseContextMap`, `ShouldUseComplexStaticContextMap`,
//! `DecideOverLiteralContextModeling`) and `c/enc/metablock.c`
//! (`MapStaticContexts`). The floating-point thresholds keep the C order.
//!
//! Format: docs/specs/rfc7932-brotli.txt. Attribution: THIRD_PARTY.md.

const command = @import("command.zig");
const hasher = @import("encode_hasher.zig");
const math = @import("encode_math.zig");

/// The reference's `BROTLI_MAX_STATIC_CONTEXTS`.
pub const max_static_contexts: usize = 13;

/// The 2-context map (`kStaticContextMapSimpleUTF8`).
pub const map_simple_utf8 = [64]u32{
    0, 0, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
};

/// The 3-context map (`kStaticContextMapContinuation`).
pub const map_continuation = [64]u32{
    1, 1, 2, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
};

/// The 13-context map (`kStaticContextMapComplexUTF8`), used only when the
/// size hint is at least 1 MiB and the 5-bit entropy test passes.
pub const map_complex_utf8 = [64]u32{
    11, 11, 12, 12, // 0 special
    0, 0, 0, 0, // 4 lf
    1, 1, 9, 9, // 8 space
    2, 2, 2, 2, // !, first after space/lf and after something else.
    1, 1, 1, 1, // "
    8, 3, 3, 3, // %
    1, 1, 1, 1, // ({[
    2, 2, 2, 2, // }])
    8, 4, 4, 4, // :;
    8, 7, 4, 4, // .
    8, 0, 0, 0, // >
    3, 3, 3, 3, // [0..9]
    5, 5, 10, 5, // [A-Z]
    5, 5, 10, 5,
    6, 6, 6, 6, // [a-z]
    6, 6, 6, 6,
};

/// The result of `DecideOverLiteralContextModeling`: the static map's
/// context count (1, 2, 3, or 13) and the map (null at one context).
pub const Decision = struct {
    num_contexts: u8,
    map: ?*const [64]u32,
};

/// The reference's `EstimateEntropy`: Shannon entropy in bits, summed in
/// the C order (no floor, `FastLog2(0) == 0`).
fn estimateEntropy(population: []const u32) f64 {
    var total: usize = 0;
    var result: f64 = 0;
    for (population) |p| {
        total += p;
        result += @as(f64, @floatFromInt(p)) * math.fastLog2(p);
    }
    result = @as(f64, @floatFromInt(total)) * math.fastLog2(total) - result;
    return result;
}

/// The reference's `ChooseContextMap`: compare the 1-context, 2-context,
/// and 3-context entropy estimates and pick the map.
fn chooseContextMap(quality: u4, bigram_histo: *const [9]u32, decision: *Decision) void {
    var monogram_histo: [3]u32 = @splat(0);
    var two_prefix_histo: [6]u32 = @splat(0);
    for (0..9) |i| {
        monogram_histo[i % 3] += bigram_histo[i];
        two_prefix_histo[i % 6] += bigram_histo[i];
    }
    var entropy: [4]f64 = undefined;
    entropy[1] = estimateEntropy(&monogram_histo);
    entropy[2] = estimateEntropy(two_prefix_histo[0..3]) +
        estimateEntropy(two_prefix_histo[3..6]);
    entropy[3] = 0;
    for (0..3) |i| {
        entropy[3] += estimateEntropy(bigram_histo[3 * i ..][0..3]);
    }
    const total: usize = monogram_histo[0] + monogram_histo[1] + monogram_histo[2];
    entropy[0] = 1.0 / @as(f64, @floatFromInt(total));
    entropy[1] *= entropy[0];
    entropy[2] *= entropy[0];
    entropy[3] *= entropy[0];
    if (quality < 7) {
        // 3 context models is a bit slower, don't use it at lower qualities.
        entropy[3] = entropy[1] * 10;
    }
    if (entropy[1] - entropy[2] < 0.2 and entropy[1] - entropy[3] < 0.2) {
        decision.* = .{ .num_contexts = 1, .map = null };
    } else if (entropy[2] - entropy[3] < 0.02) {
        decision.* = .{ .num_contexts = 2, .map = &map_simple_utf8 };
    } else {
        decision.* = .{ .num_contexts = 3, .map = &map_continuation };
    }
}

/// The reference's `ShouldUseComplexStaticContextMap`: sample 64-byte
/// strides of the 5 most significant literal bits against the 13-context
/// complex map; the 1 MiB size-hint gate and the 3-bit/0.2-bit thresholds
/// are the reference's.
fn shouldUseComplexStaticContextMap(
    window: hasher.Window,
    start_pos: usize,
    length: usize,
    size_hint: usize,
    decision: *Decision,
) bool {
    if (size_hint < (1 << 20)) return false;
    const end_pos = start_pos + length;
    var arena: [32 * (max_static_contexts + 1)]u32 = @splat(0);
    const combined_histo = arena[0..32];
    const context_histo = arena[32..];
    var total: u32 = 0;
    var entropy: [3]f64 = undefined;
    var pos = start_pos;
    while (pos + 64 <= end_pos) : (pos += 4096) {
        const stride_end_pos = pos + 64;
        var prev2 = window.get(pos);
        var prev1 = window.get(pos + 1);
        var p = pos + 2;
        while (p < stride_end_pos) : (p += 1) {
            const literal = window.get(p);
            const ctx: usize = command.literalContext(.utf8, prev1, prev2);
            const context: usize = map_complex_utf8[ctx];
            total += 1;
            combined_histo[literal >> 3] += 1;
            context_histo[(context << 5) + (literal >> 3)] += 1;
            prev2 = prev1;
            prev1 = literal;
        }
    }
    entropy[1] = estimateEntropy(combined_histo);
    entropy[2] = 0;
    for (0..max_static_contexts) |i| {
        entropy[2] += estimateEntropy(context_histo[i << 5 ..][0..32]);
    }
    entropy[0] = 1.0 / @as(f64, @floatFromInt(total));
    entropy[1] *= entropy[0];
    entropy[2] *= entropy[0];
    if (entropy[2] > 3.0 or entropy[1] - entropy[2] < 0.2) {
        return false;
    }
    decision.* = .{ .num_contexts = max_static_contexts, .map = &map_complex_utf8 };
    return true;
}

/// The reference's `DecideOverLiteralContextModeling`. At `q4` (below
/// `MIN_QUALITY_FOR_CONTEXT_MODELING`) and for meta-blocks shorter than 64
/// bytes it leaves the one-context default.
pub fn decideOverLiteralContextModeling(
    window: hasher.Window,
    start_pos: usize,
    length: usize,
    quality: u4,
    size_hint: usize,
) Decision {
    var decision: Decision = .{ .num_contexts = 1, .map = null };
    if (quality < 5 or length < 64) return decision;
    if (shouldUseComplexStaticContextMap(window, start_pos, length, size_hint, &decision)) {
        return decision;
    }
    const end_pos = start_pos + length;
    var bigram_prefix_histo: [9]u32 = @splat(0);
    const lut = [4]usize{ 0, 0, 1, 2 };
    var pos = start_pos;
    while (pos + 64 <= end_pos) : (pos += 4096) {
        const stride_end_pos = pos + 64;
        var prev: usize = lut[window.get(pos) >> 6] * 3;
        var p = pos + 1;
        while (p < stride_end_pos) : (p += 1) {
            const literal = window.get(p);
            bigram_prefix_histo[prev + lut[literal >> 6]] += 1;
            prev = lut[literal >> 6] * 3;
        }
    }
    chooseContextMap(quality, &bigram_prefix_histo, &decision);
    return decision;
}

/// The reference's `BrotliParseAsUTF8`: decode one UTF-8 sequence at
/// `window[start..]` within `size` bytes, or a symbol above the Unicode
/// range for an invalid byte. Returns the symbol and bytes consumed.
fn parseAsUtf8(window: hasher.Window, start: usize, size: usize) struct {
    symbol: u32,
    bytes_read: usize,
} {
    const b0 = window.get(start);
    if ((b0 & 0x80) == 0) {
        if (b0 > 0) return .{ .symbol = b0, .bytes_read = 1 };
    }
    if (size > 1 and (b0 & 0xE0) == 0xC0) {
        const b1 = window.get(start + 1);
        if ((b1 & 0xC0) == 0x80) {
            const symbol: u32 = ((@as(u32, b0 & 0x1F) << 6) | @as(u32, b1 & 0x3F));
            if (symbol > 0x7F) return .{ .symbol = symbol, .bytes_read = 2 };
        }
    }
    if (size > 2 and (b0 & 0xF0) == 0xE0) {
        const b1 = window.get(start + 1);
        const b2 = window.get(start + 2);
        if ((b1 & 0xC0) == 0x80 and (b2 & 0xC0) == 0x80) {
            const symbol: u32 = ((@as(u32, b0 & 0x0F) << 12) |
                (@as(u32, b1 & 0x3F) << 6) | @as(u32, b2 & 0x3F));
            if (symbol > 0x7FF) return .{ .symbol = symbol, .bytes_read = 3 };
        }
    }
    if (size > 3 and (b0 & 0xF8) == 0xF0) {
        const b1 = window.get(start + 1);
        const b2 = window.get(start + 2);
        const b3 = window.get(start + 3);
        if ((b1 & 0xC0) == 0x80 and (b2 & 0xC0) == 0x80 and (b3 & 0xC0) == 0x80) {
            const symbol: u32 = ((@as(u32, b0 & 0x07) << 18) |
                (@as(u32, b1 & 0x3F) << 12) | (@as(u32, b2 & 0x3F) << 6) |
                @as(u32, b3 & 0x3F));
            if (symbol > 0xFFFF and symbol <= 0x10FFFF) {
                return .{ .symbol = symbol, .bytes_read = 4 };
            }
        }
    }
    return .{ .symbol = 0x110000 | @as(u32, b0), .bytes_read = 1 };
}

/// The reference's `BrotliIsMostlyUTF8`: is at least `min_fraction` of the
/// `length` bytes at `start` valid UTF-8?
pub fn isMostlyUtf8(
    window: hasher.Window,
    start: usize,
    length: usize,
    min_fraction: f64,
) bool {
    var size_utf8: usize = 0;
    var i: usize = 0;
    while (i < length) {
        const parsed = parseAsUtf8(window, start + i, length - i);
        i += parsed.bytes_read;
        if (parsed.symbol < 0x110000) size_utf8 += parsed.bytes_read;
    }
    return @as(f64, @floatFromInt(size_utf8)) >
        min_fraction * @as(f64, @floatFromInt(length));
}

/// The reference's `kMinUTF8Ratio`.
pub const min_utf8_ratio: f64 = 0.75;

/// The reference's `ChooseContextMode`: at q10 and above, a meta-block that
/// is not mostly UTF-8 uses the SIGNED context mode; every other quality
/// (and a mostly-UTF-8 block) uses UTF8. Returns the 2-bit wire mode.
pub fn chooseContextMode(
    quality: u4,
    window: hasher.Window,
    start: usize,
    length: usize,
) u2 {
    if (quality >= 10 and !isMostlyUtf8(window, start, length, min_utf8_ratio)) {
        return 3;
    }
    return 2;
}

/// The reference's `MapStaticContexts`: replicate a static map across the
/// literal block types, offsetting each type's context values into its own
/// histogram range.
pub fn mapStaticContexts(
    num_types: usize,
    num_contexts: usize,
    static_map: *const [64]u32,
    context_map: []u32,
) void {
    for (0..num_types) |i| {
        const offset: u32 = @intCast(i * num_contexts);
        for (0..64) |j| {
            context_map[(i << 6) + j] = offset + static_map[j];
        }
    }
}
