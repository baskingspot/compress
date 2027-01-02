//! Fuzz targets for the bzip2 decoder: the one-shot `decode.decompress`, the
//! streaming `Reader` over tiny input chunks, the framing/tree layers, the
//! Huffman table builder, the bit reader, and the amplification caps.
//!
//! The corpus is `golden.zig`'s hand-built, dsnet, and Go vectors, each
//! verified against libbz2 1.0.8; the differential that is available
//! in-process is the one-shot against the streaming `Reader`, whose output
//! and error detail must agree (minus `BufferTooSmall`, which only the
//! one-shot has). Every target caps its per-iteration input, output, and
//! call count, so a budget run finishes and a hostile stream cannot spin.
//!
//! Targets, each with its property in its doc comment:
//!   - `fuzzGoldenCorpus`: every vector at exact/slack/short caps, sentinel
//!     checked, refusal classes pinned
//!   - `fuzzTruncation`: a strict prefix is `Truncated` or the full refusal,
//!     through both the one-shot and the reader over tiny chunks
//!   - `fuzzCorruption`: the mutation taxonomy (truncate, flips, runs, tail)
//!     against the one-shot and reader, with the differential checked
//!   - `fuzzReaderMachinery`: the consumer surface (`peek`/`take`/`discard`/
//!     `stream`/poll), tiny chunks, the exact boundary, sticky end, and
//!     `StreamTooLong`
//!   - `fuzzAmplification`: a 46,620,000-byte level-9 block and the level-1
//!     RLE2 block refused by a bounded cap, streaming output bounded
//!   - `fuzzBits`: the MSB-first reader against a bit model, and `attach`
//!   - `fuzzHuffman`: random (including degenerate) length arrays: tables
//!     build, perm is a permutation, decode returns a symbol or a named error
//!   - `fuzzFrameLayers`: header, magic, block header, symbol map, selectors,
//!     and code lengths over arbitrary bytes, with their invariants checked
//!   - `fuzzEncodeRoundTrip`: bounded inputs at every level: one-shot bytes
//!     equal a chunked Writer's, decode back with the sentinel checked, and
//!     an injected RLE1 run covers the count-byte boundary
//!
//! Run with `just fuzz <budget>` (safe mode only: a debug-mode fuzz run hits
//! ziglang/zig#30655). Spec: C:decompress.c, C:huffman.c, C:bzlib.c,
//! C:compress.c, C:blocksort.c; T §2.2.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const print = std.debug.print;
const testing = std.testing;
const Smith = testing.Smith;
const math = std.math;
const mem = std.mem;

const fastmem = @import("fastmem");

const internal = @import("../internal/root.zig");
const State = internal.reader.State;
const sentinel = internal.sentinel;
const bits = @import("bits.zig");
const common = @import("common.zig");
const decode = @import("decode.zig");
const encode = @import("encode.zig");
const frame = @import("frame.zig");
const golden = @import("golden.zig");
const huffman = @import("huffman.zig");
const Reader = @import("Reader.zig");
const Writer = @import("Writer.zig");
const repeat = @import("../repeat.zig");

// ---------------------------------------------------------------------------
// Shared harness
// ---------------------------------------------------------------------------

/// Bytes past a decode's cap checked on every one-shot decode.
const guard_len: usize = 64;
/// The widest decoded vector (`two_block_level1`'s 120,000 bytes) plus slack.
const out_max: usize = 131_072;
/// A stream handed to a target is at most this long (widest corpus stream is
/// the 380-byte randomized block); mutations may grow it.
const source_max: usize = 1024;
const growth_max: usize = 64;
const mutation_max: usize = source_max + growth_max;

/// A Smith-chosen value in `[at_least, at_most]`.
fn rangeAtMost(smith: *Smith, at_least: usize, at_most: usize) usize {
    assert(at_least <= at_most);
    assert(at_most <= math.maxInt(u32));
    return smith.valueRangeAtMost(u32, @intCast(at_least), @intCast(at_most));
}

fn u64Le(comptime value: u64) [8]u8 {
    var out: [8]u8 = undefined;
    mem.writeInt(u64, &out, value, .little);
    return out;
}

fn indexSeed(comptime index: usize) [64]u8 {
    var seed: [64]u8 = @splat(0);
    seed[0..8].* = u64Le(index);
    return seed;
}

/// A length-prefixed raw-stream seed, in Smith's serialized form: a
/// `u32-le` length then the stream bytes. The fields after it read as zeros.
fn streamSeed(comptime stream: []const u8) [4 + stream.len]u8 {
    var seed: [4 + stream.len]u8 = @splat(0);
    seed[0] = @truncate(stream.len);
    seed[1] = @truncate(stream.len >> 8);
    seed[2] = @truncate(stream.len >> 16);
    seed[3] = @truncate(stream.len >> 24);
    for (stream, 0..) |byte, i| seed[4 + i] = byte;
    return seed;
}

/// Heap-allocated workspace: the two decoded buffers, the one-shot state,
/// and the reader's block workspace. Too large for a test stack.
const Storage = struct {
    out: [out_max + guard_len]u8 = undefined,
    read_out: [out_max + guard_len]u8 = undefined,
    one_shot: decode.Buffer = undefined,
    reader_buf: Reader.Buffer = undefined,
    chunk: [64]u8 = undefined,
};

/// A bounded reader pump: a reader that neither serves bytes nor fails
/// inside its call budget is `error.PumpStalled`, never a timeout.
const Stop = enum { end_of_stream, read_failed, output_full };

const Pumped = struct {
    served: usize,
    stop: Stop,
    detail: ?Reader.Error,
};

fn pumpLimit(out_len: usize, source_len: usize) usize {
    return 64 + 4 * source_len + 2 * out_len;
}

fn pumpReader(r: *Reader, out: []u8) !Pumped {
    var w: Io.Writer = .fixed(out);
    const call_limit = pumpLimit(out.len, 4 * 1024);
    var calls: usize = 0;
    var stalls: usize = 0;
    var served: usize = 0;
    while (true) {
        calls += 1;
        if (calls > call_limit) return error.PumpStalled;
        const n = r.reader.stream(&w, .unlimited) catch |err| switch (err) {
            error.EndOfStream => return .{
                .served = served,
                .stop = .end_of_stream,
                .detail = null,
            },
            error.ReadFailed => return .{
                .served = served,
                .stop = .read_failed,
                .detail = r.err,
            },
            error.WriteFailed => return .{
                .served = served,
                .stop = .output_full,
                .detail = null,
            },
        };
        served += n;
        stalls = if (n == 0) stalls + 1 else 0;
        if (stalls > 16) return error.PumpStalled;
    }
}

/// Stream `source` through a fresh `Reader` over a `chunk_len`-byte Limited
/// input (0 hands the whole slice at once), writing at most `out_len` bytes.
fn streamDecode(storage: *Storage, source: []const u8, chunk_len: usize, out_len: usize) !Pumped {
    sentinel.fill(&storage.read_out);
    var fixed_in: Io.Reader = .fixed(source);
    var limited: Io.Reader.Limited = undefined;
    const input: *Io.Reader = if (chunk_len == 0) &fixed_in else blk: {
        limited = .init(&fixed_in, .unlimited, storage.chunk[0..chunk_len]);
        break :blk &limited.interface;
    };
    var r: Reader = .init(input, &storage.reader_buf);
    return pumpReader(&r, storage.read_out[0..out_len]);
}

/// The one-shot's name for a reader refusal, or null for reader-only names.
fn sharedName(err: Reader.Error) ?decode.DecompressError {
    return switch (err) {
        error.Truncated => error.Truncated,
        error.BadHeader => error.BadHeader,
        error.BadBlockMagic => error.BadBlockMagic,
        error.BadSymbolMap => error.BadSymbolMap,
        error.BadTreeCount => error.BadTreeCount,
        error.BadSelectorCount => error.BadSelectorCount,
        error.BadSelector => error.BadSelector,
        error.BadCodeLength => error.BadCodeLength,
        error.BadHuffmanCode => error.BadHuffmanCode,
        error.BadRunLength => error.BadRunLength,
        error.BlockOverflow => error.BlockOverflow,
        error.BadOrigPtr => error.BadOrigPtr,
        error.BadBwt => error.BadBwt,
        error.BadRle => error.BadRle,
        error.WrongBlockChecksum => error.WrongBlockChecksum,
        error.WrongStreamChecksum => error.WrongStreamChecksum,
        error.StreamTooLong, error.ReadFailed, error.EndOfStream => null,
    };
}

// ---------------------------------------------------------------------------
// The corpus
// ---------------------------------------------------------------------------

const Vector = struct {
    name: []const u8,
    stream: []const u8,
    plain: []const u8 = "",
    block_boundary: ?u32 = null,
    refusal: ?decode.DecompressError = null,
};

const vectors = [_]Vector{
    .{ .name = "empty_level1", .stream = golden.empty_streams[0][0..] },
    .{ .name = "empty_level9", .stream = golden.empty_streams[8][0..] },
    .{ .name = "min_sym_map", .stream = &golden.min_sym_map, .plain = &[_]u8{0x00} },
    .{ .name = "junk_padding", .stream = &golden.junk_padding, .plain = &[_]u8{0x00} },
    .{ .name = "hello_world", .stream = &golden.hello_world, .plain = "Hello, world!" },
    .{
        .name = "hello_world_two_blocks",
        .stream = &golden.hello_world_two_blocks,
        .plain = "Hello, world!Hello, world!",
        .block_boundary = "Hello, world!".len,
    },
    .{ .name = "go_hello_world", .stream = &golden.go_hello_world, .plain = "hello world\n" },
    .{
        .name = "go_zeros_32",
        .stream = &golden.go_zeros_32,
        .plain = repeat.repeatString("\x00", 32),
    },
    .{
        .name = "go_random_rle1",
        .stream = &golden.go_random_rle1,
        .plain = &golden.go_random_rle1_plain,
    },
    .{ .name = "prefix_trees_1", .stream = &golden.prefix_trees_1, .plain = "03791589269" },
    .{ .name = "prefix_trees_2", .stream = &golden.prefix_trees_2, .plain = "071876222607" },
    .{ .name = "non_reversible_bwt", .stream = &golden.non_reversible_bwt, .plain = golden.a404 },
    .{ .name = "rle1_1", .stream = &golden.rle1_1, .plain = repeat.repeatString("A", 259) },
    .{ .name = "rle1_2", .stream = &golden.rle1_2, .plain = "AAAA" },
    .{ .name = "rle1_4", .stream = &golden.rle1_4, .plain = "AAAAAAAA" },
    .{ .name = "rle1_5", .stream = &golden.rle1_5, .plain = "AAAAAAAA" },
    .{
        .name = "randomized",
        .stream = &golden.randomized_stream,
        .plain = &golden.randomized_plain,
    },
    .{
        .name = "two_block_level1",
        .stream = &golden.two_block_level1,
        .plain = repeat.repeatString("abcdefghij", 12_000),
        .block_boundary = 99_981, // C:bzlib.c:194. No RLE1 runs.
    },
    // Refusals, one per named class the corpus pins.
    .{ .name = "bad_header_level", .stream = &golden.bad_header_level, .refusal = error.BadHeader },
    .{ .name = "bad_header_magic", .stream = &golden.bad_header_magic, .refusal = error.BadHeader },
    .{
        .name = "bad_block_magic",
        .stream = &golden.bad_block_magic,
        .refusal = error.BadBlockMagic,
    },
    .{ .name = "bad_end_magic", .stream = &golden.bad_end_magic, .refusal = error.BadBlockMagic },
    .{
        .name = "bad_block_crc",
        .stream = &golden.bad_block_crc,
        .refusal = error.WrongBlockChecksum,
    },
    .{
        .name = "bad_stream_crc",
        .stream = &golden.bad_stream_crc,
        .refusal = error.WrongStreamChecksum,
    },
    .{ .name = "bad_sym_map", .stream = &golden.bad_sym_map, .refusal = error.BadSymbolMap },
    .{ .name = "min_trees", .stream = &golden.min_trees, .refusal = error.BadTreeCount },
    .{ .name = "max_trees", .stream = &golden.max_trees, .refusal = error.BadTreeCount },
    .{
        .name = "min_tree_sels",
        .stream = &golden.min_tree_sels,
        .refusal = error.BadSelectorCount,
    },
    .{
        .name = "invalid_tree_sels_1",
        .stream = &golden.invalid_tree_sels_1,
        .refusal = error.BadSelector,
    },
    .{
        .name = "invalid_tree_sels_2",
        .stream = &golden.invalid_tree_sels_2,
        .refusal = error.BadSelector,
    },
    .{ .name = "empty_block", .stream = &golden.empty_block, .refusal = error.BadOrigPtr },
    .{ .name = "prefix_bits_2", .stream = &golden.prefix_bits_2, .refusal = error.BadCodeLength },
    .{ .name = "prefix_bits_4", .stream = &golden.prefix_bits_4, .refusal = error.BadCodeLength },
    .{ .name = "prefix_bits_5", .stream = &golden.prefix_bits_5, .refusal = error.BadCodeLength },
    .{ .name = "prefix_bits_7", .stream = &golden.prefix_bits_7, .refusal = error.BadCodeLength },
    .{
        .name = "prefix_trees_3",
        .stream = &golden.prefix_trees_3,
        .refusal = error.BadHuffmanCode,
    },
    .{ .name = "rle1_3", .stream = &golden.rle1_3, .refusal = error.BadRle },
    .{ .name = "rle2_2", .stream = &golden.rle2_2, .refusal = error.BlockOverflow },
    .{ .name = "rle2_6", .stream = &golden.rle2_6, .refusal = error.BadRunLength },
    .{ .name = "go_issue_8363", .stream = &golden.go_issue_8363, .refusal = error.Truncated },
    .{
        .name = "go_issue_13941",
        .stream = &golden.go_issue_13941,
        .refusal = error.BlockOverflow,
    },
    .{
        .name = "go_bad_huffman_delta",
        .stream = &golden.go_bad_huffman_delta,
        .refusal = error.BadCodeLength,
    },
};

const widest_stream = blk: {
    var most: usize = 0;
    for (vectors) |vector| most = @max(most, vector.stream.len);
    break :blk most;
};

const corpus_seeds: [vectors.len][]const u8 = blk: {
    var out: [vectors.len][]const u8 = undefined;
    for (&out, 0..) |*seed, i| seed.* = &index_seed_bytes[i];
    break :blk out;
};

const index_seed_bytes: [vectors.len][64]u8 = blk: {
    var out: [vectors.len][64]u8 = undefined;
    for (&out, 0..) |*seed, i| seed.* = indexSeed(i);
    break :blk out;
};

const stream_seeds: [vectors.len][]const u8 = blk: {
    var out: [vectors.len][]const u8 = undefined;
    for (&out, 0..) |*seed, i| {
        const len = 4 + vectors[i].stream.len;
        seed.* = stream_seed_bytes[i][0..len];
    }
    break :blk out;
};

const stream_seed_bytes: [vectors.len][4 + widest_stream]u8 = blk: {
    @setEvalBranchQuota(100_000);
    var out: [vectors.len][4 + widest_stream]u8 = undefined;
    for (&out, 0..) |*slot, i| {
        const seed = streamSeed(vectors[i].stream);
        for (slot, 0..) |*byte, j| byte.* = if (j < seed.len) seed[j] else 0;
    }
    break :blk out;
};

// ---------------------------------------------------------------------------
// Targets
// ---------------------------------------------------------------------------

/// Every corpus vector at its exact cap, with slack, and one byte short.
fn fuzzGoldenCorpus(_: void, smith: *Smith) anyerror!void {
    const vector = &vectors[rangeAtMost(smith, 0, vectors.len - 1)];
    var target: [out_max + guard_len]u8 = undefined;
    sentinel.fill(&target);
    if (vector.refusal) |want| {
        try testing.expectError(want, decode.decompress(vector.stream, target[0..out_max]));
        try sentinel.expect(&target, out_max);
        return;
    }
    const cap: usize = switch (rangeAtMost(smith, 0, 2)) {
        0 => @min(vector.plain.len, out_max),
        1 => @min(vector.plain.len + rangeAtMost(smith, 1, guard_len), out_max),
        else => @min(vector.plain.len -| 1, out_max),
    };
    const result = decode.decompress(vector.stream, target[0..cap]);
    if (vector.plain.len > cap) {
        try testing.expectError(error.BufferTooSmall, result);
        try sentinel.expect(&target, cap);
        return;
    }
    const n = try result;
    try testing.expectEqual(vector.plain.len, n);
    try testing.expectEqualSlices(u8, vector.plain, target[0..n]);
    try sentinel.expect(&target, n);
}

/// A strict prefix of a corpus stream, through the one-shot and the reader
/// over tiny input chunks. A valid stream's prefix is `Truncated`; a refusal
/// vector's prefix is `Truncated` or the full refusal. Both entry points must
/// agree on the class.
fn fuzzTruncation(storage: *Storage, smith: *Smith) anyerror!void {
    const vector = &vectors[rangeAtMost(smith, 0, vectors.len - 1)];
    const cut = if (vector.stream.len == 0) 0 else rangeAtMost(smith, 0, vector.stream.len - 1);
    const source = vector.stream[0..cut];

    sentinel.fill(&storage.out);
    const result = decode.decompress(source, storage.out[0..out_max]);
    try sentinel.expect(&storage.out, out_max);
    if (result) |n| {
        print("bzip2 fuzz: prefix of {s} decoded {d} bytes\n", .{ vector.name, n });
        return error.ShortDecode;
    } else |err| {
        const ok = err == error.Truncated or
            (vector.refusal != null and err == vector.refusal.?);
        if (!ok) {
            print(
                "bzip2 fuzz: prefix of {s} cut at {d} refused with {t}\n",
                .{ vector.name, cut, err },
            );
            return error.TruncationClass;
        }
        const chunk_len = rangeAtMost(smith, 1, 8);
        const streamed = try streamDecode(storage, source, chunk_len, out_max);
        try testing.expectEqual(Stop.read_failed, streamed.stop);
        const detail = streamed.detail.?;
        const shared = sharedName(detail) orelse {
            print("bzip2 fuzz: reader-only refusal {t} on a prefix\n", .{detail});
            return error.ReaderOnlyRefusal;
        };
        if (shared != err) {
            print(
                "bzip2 fuzz: prefix of {s}: one-shot {t}, reader {t}\n",
                .{ vector.name, err, shared },
            );
            return error.ReaderTruncationClass;
        }
    }
}

/// The mutation operators: a valid stream corrupted or extended.
const Mutation = enum(u8) {
    none,
    truncate,
    flip_bit,
    flip_byte,
    zero_run,
    fill_run,
    drop_run,
    duplicate_run,
    insert_run,
    append_tail,
};

fn applyMutation(
    op: Mutation,
    base: []const u8,
    out: []u8,
    at: usize,
    run: usize,
    value: usize,
) []const u8 {
    // aarch64-macos takes fastmem's generic Zig unroll path; raise the quota.
    @setEvalBranchQuota(100_000);
    assert(out.len >= base.len + growth_max);
    const len = base.len;
    switch (op) {
        .none => {
            fastmem.copy(u8, out[0..len], base);
            return out[0..len];
        },
        .truncate => {
            const cut = if (len == 0) 0 else at % len;
            fastmem.copy(u8, out[0..cut], base[0..cut]);
            return out[0..cut];
        },
        .flip_bit, .flip_byte => {
            fastmem.copy(u8, out[0..len], base);
            if (len == 0) return out[0..0];
            if (op == .flip_bit) {
                const bit = at % (len * 8);
                out[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
            } else {
                out[at % len] ^= @intCast(1 + value % 255);
            }
            return out[0..len];
        },
        .zero_run, .fill_run => {
            fastmem.copy(u8, out[0..len], base);
            if (len == 0) return out[0..0];
            const start = at % len;
            const count = @min(1 + run % 32, len - start);
            const byte: u8 = if (op == .zero_run) 0 else @intCast(value);
            fastmem.set(u8, out[start..][0..count], byte);
            return out[0..len];
        },
        .drop_run => {
            if (len == 0) return out[0..0];
            const start = at % len;
            const count = @min(1 + run % 32, len - start);
            const tail_len = len - start - count;
            fastmem.copy(u8, out[0..start], base[0..start]);
            fastmem.copy(u8, out[start..][0..tail_len], base[start + count ..][0..tail_len]);
            return out[0 .. start + tail_len];
        },
        .duplicate_run => {
            const start = if (len == 0) 0 else at % len;
            const count = @min(1 + run % 16, @min(len - start, growth_max));
            fastmem.copy(u8, out[0..len], base);
            fastmem.copy(u8, out[len..][0..count], base[start..][0..count]);
            return out[0 .. len + count];
        },
        .insert_run => {
            const start = if (len == 0) 0 else at % (len + 1);
            const count = @min(1 + run % 16, growth_max);
            fastmem.copy(u8, out[0..start], base[0..start]);
            fastmem.set(u8, out[start..][0..count], @intCast(value));
            fastmem.copy(u8, out[start + count ..][0 .. len - start], base[start..]);
            return out[0 .. len + count];
        },
        .append_tail => {
            const count = 1 + run % 16;
            fastmem.copy(u8, out[0..len], base);
            fastmem.set(u8, out[len..][0..count], @intCast(value));
            return out[0 .. len + count];
        },
    }
}

/// The mutation taxonomy over the corpus, one-shot against the reader. A
/// decoded output must match byte for byte with its tail untouched; an error
/// class must agree across the entry points; a cap overrun skips the detail.
fn fuzzCorruption(storage: *Storage, smith: *Smith) anyerror!void {
    var raw_buf: [source_max]u8 = undefined;
    const raw_len = smith.slice(&raw_buf);
    const op = smith.value(Mutation);
    const at = rangeAtMost(smith, 0, 1 << 20);
    const run = rangeAtMost(smith, 0, 1 << 16);
    const value = rangeAtMost(smith, 0, 255);
    var mutated: [mutation_max]u8 = undefined;
    const source = applyMutation(op, raw_buf[0..raw_len], &mutated, at, run, value);

    sentinel.fill(&storage.out);
    const result = decode.decompress(source, storage.out[0..out_max]);
    const chunk_len = rangeAtMost(smith, 0, 8);
    const streamed = try streamDecode(storage, source, chunk_len, out_max);
    if (result) |n| {
        try sentinel.expect(&storage.out, n);
        try testing.expectEqual(Stop.end_of_stream, streamed.stop);
        try testing.expectEqual(n, streamed.served);
        try testing.expectEqualSlices(u8, storage.out[0..n], storage.read_out[0..n]);
        try sentinel.expect(&storage.read_out, n);
        return;
    } else |err| {
        if (err == error.BufferTooSmall) {
            // The mutated stream may be an amplification bomb; the reader
            // stops at its output cap or refuses, never spins.
            try testing.expect(streamed.stop == .output_full or streamed.stop == .read_failed);
            try sentinel.expect(&storage.out, out_max);
            return;
        }
        try sentinel.expect(&storage.out, out_max);
        try testing.expectEqual(Stop.read_failed, streamed.stop);
        const detail = streamed.detail.?;
        const shared = sharedName(detail) orelse {
            print("bzip2 fuzz: reader-only refusal {t}\n", .{detail});
            return error.ReaderOnlyRefusal;
        };
        if (shared != err) {
            print(
                "bzip2 fuzz: one-shot {t}, reader {t} on op {s}\n",
                .{ err, shared, @tagName(op) },
            );
            return error.DetailMismatch;
        }
    }
}

const ReaderOp = enum(u8) { peek, take, discard, stream, poll };

fn expectStreamTooLong(r: *Reader, result: Io.Reader.Error![]u8) !void {
    try testing.expectError(error.ReadFailed, result);
    try testing.expectEqual(State.failed, r.state);
    try testing.expectEqual(@as(?Reader.Error, error.StreamTooLong), r.err);
    // Unlike LZ4, bzip2 drops unread bytes on failure.
    try testing.expectError(error.ReadFailed, r.reader.peek(1));
    try testing.expectEqual(State.failed, r.state);
    try testing.expectEqual(@as(?Reader.Error, error.StreamTooLong), r.err);
}

/// The reader's consumer surface over the small valid vectors: `peek`,
/// `take`, `discard`, `stream`, the zero-length poll, tiny input chunks, the
/// exact boundary, the sticky clean end, and the `StreamTooLong` cap.
fn fuzzReaderMachinery(storage: *Storage, smith: *Smith) anyerror!void {
    const small = vectors[0..17]; // Each block fits in one fill of the selectors array.
    const vector = &small[rangeAtMost(smith, 0, small.len - 1)];
    assert(vector.refusal == null);
    const plain = vector.plain;
    const boundary = vector.block_boundary orelse plain.len;
    var cap_input: Io.Reader = .fixed(vector.stream);
    var capped: Reader = .init(&cap_input, &storage.reader_buf);
    try expectStreamTooLong(&capped, capped.reader.peek(capped.reader.buffer.len + 1));

    const chunk_len = 1 + rangeAtMost(smith, 0, 7);
    var fixed_in: Io.Reader = .fixed(vector.stream);
    var limited: Io.Reader.Limited = .init(&fixed_in, .unlimited, storage.chunk[0..chunk_len]);
    var r: Reader = .init(&limited.interface, &storage.reader_buf);
    var pos: usize = 0;
    const ops = 1 + rangeAtMost(smith, 0, 31);
    for (0..ops) |_| {
        const remaining = plain.len - pos;
        const op = smith.value(ReaderOp);
        if (remaining == 0 and op != .poll) continue;
        switch (op) {
            .peek, .take => {
                const n = 1 + rangeAtMost(smith, 0, @min(remaining, 64) - 1);
                const result = if (op == .peek) r.reader.peek(n) else r.reader.take(n);
                // The next block needs the selectors that hold the unread bytes.
                if (pos < boundary and pos + n > boundary) return expectStreamTooLong(&r, result);
                try testing.expectEqualSlices(u8, plain[pos..][0..n], try result);
                if (op == .take) pos += n;
            },
            .discard => {
                const n = 1 + rangeAtMost(smith, 0, @min(remaining, 64) - 1);
                // Io.Reader discards buffered bytes, then pumps once. Each small
                // block fits in one fill, so a fresh discard stops at its end.
                const fresh = r.reader.bufferedLen() == 0;
                const want = if (fresh and pos < boundary) @min(n, boundary - pos) else n;
                const discarded = try r.reader.discard(.limited(n));
                try testing.expectEqual(want, discarded);
                pos += discarded;
            },
            .stream => {
                var buf: [128]u8 = undefined;
                var w: Io.Writer = .fixed(&buf);
                const n = try r.reader.stream(&w, .limited(buf.len));
                try testing.expect(n <= remaining);
                try testing.expectEqualSlices(u8, plain[pos..][0..n], buf[0..n]);
                pos += n;
            },
            .poll => {
                var sink: Io.Writer.Discarding = .init(&.{});
                const n = try r.reader.stream(&sink.writer, .limited(0));
                try testing.expectEqual(@as(usize, 0), n);
                try testing.expect(r.err == null);
            },
        }
    }
    // Drain the rest, then check the clean sticky end and the boundary.
    const rest = storage.read_out[0 .. plain.len - pos + guard_len];
    sentinel.fill(rest);
    var w: Io.Writer = .fixed(rest);
    const served = try r.reader.streamRemaining(&w);
    try testing.expectEqual(plain.len - pos, served);
    try testing.expectEqualSlices(u8, plain[pos..], rest[0..served]);
    try sentinel.expect(rest, served);
    try testing.expectEqual(State.done, r.state);
    try testing.expect(r.err == null);
    var sink: Io.Writer.Discarding = .init(&.{});
    try testing.expectError(error.EndOfStream, r.reader.stream(&sink.writer, .unlimited));
    try testing.expectEqual(vector.stream.len, fixed_in.seek);
    try testing.expectEqual(0, limited.interface.bufferedLen());
}

/// The amplification cap, cheaply: a level-1 block of 100 `0xff` symbols
/// expands to 5,180 bytes (the level-9 46,620,000-byte bound is pinned by
/// the unit test and `max_block_expansion`), refused by any cap below it
/// with the guard untouched; the streaming reader stops at its own output
/// cap. Tiny input, small work, the same refusal path.
fn fuzzAmplification(storage: *Storage, smith: *Smith) anyerror!void {
    const stream = &golden.amplification_tiny;
    const cap = rangeAtMost(smith, 0, 4096);
    sentinel.fill(&storage.out);
    try testing.expectError(error.BufferTooSmall, decode.decompress(stream, storage.out[0..cap]));
    try sentinel.expect(&storage.out, cap);

    const out_len = 1024;
    const streamed = try streamDecode(storage, stream, rangeAtMost(smith, 0, 8), out_len);
    try testing.expectEqual(Stop.output_full, streamed.stop);
    try sentinel.expect(&storage.read_out, out_len);
}

// ---------------------------------------------------------------------------
// The layers
// ---------------------------------------------------------------------------

/// The MSB-first bit reader against a bit model, plus `attach` on a seam.
fn fuzzBits(_: void, smith: *Smith) anyerror!void {
    var source_buf: [source_max]u8 = undefined;
    const source = source_buf[0..smith.slice(&source_buf)];
    var br: bits.BitReader = .init(source);
    var pos: usize = 0;
    const ops = 1 + rangeAtMost(smith, 0, 63);
    var op: usize = 0;
    while (op < ops) : (op += 1) {
        const n: u6 = @intCast(1 + rangeAtMost(smith, 0, bits.max_read_bits - 1));
        const want = modelBits(source, pos, n);
        if (pos + n <= source.len * 8) {
            try testing.expectEqual(want, try br.take(n));
            pos += n;
            try testing.expectEqual(@as(u64, @intCast(pos)), br.bit_pos);
        } else {
            try testing.expectError(error.Truncated, br.take(n));
            try testing.expectEqual(@as(u64, @intCast(pos)), br.bit_pos);
        }
    }
    // Attach over a fresh window of the same stream at the next byte.
    const loaded: u64 = br.loadedBytes();
    if (loaded <= source.len) {
        br.attach(source[@intCast(loaded)..], loaded);
        const n: u6 = @intCast(1 + rangeAtMost(smith, 0, 15));
        if (pos + n <= source.len * 8) {
            try testing.expectEqual(modelBits(source, pos, n), try br.take(n));
        } else {
            try testing.expectError(error.Truncated, br.take(n));
        }
    }
}

fn modelBits(source: []const u8, pos: usize, n: u6) u32 {
    var value: u32 = 0;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const bit_pos = pos + i;
        const bit: u32 = if (bit_pos / 8 < source.len)
            (source[bit_pos / 8] >> @intCast(7 - bit_pos % 8)) & 1
        else
            0;
        value = (value << 1) | bit;
    }
    return value;
}

/// Random length arrays (including degenerate trees): the tables build, the
/// perm prefix is a permutation of the alphabet, and decode returns a symbol
/// inside the alphabet or one of the two named errors.
fn fuzzHuffman(_: void, smith: *Smith) anyerror!void {
    const alpha = rangeAtMost(smith, 3, 40);
    var lengths: [258]u8 = undefined;
    for (lengths[0..alpha]) |*length| {
        length.* = @intCast(1 + rangeAtMost(smith, 0, 19));
    }
    var limit: [258]i32 = undefined;
    var base: [258]i32 = undefined;
    var perm: [258]u16 = undefined;
    const range = huffman.lengthRange(lengths[0..alpha]);
    huffman.createDecodeTables(
        &limit,
        &base,
        &perm,
        lengths[0..alpha],
        range.min,
        range.max,
        alpha,
    );
    var seen: [258]bool = @splat(false);
    for (perm[0..alpha]) |symbol| {
        try testing.expect(symbol < alpha);
        try testing.expect(!seen[symbol]);
        seen[symbol] = true;
    }

    var source_buf: [64]u8 = undefined;
    const source = source_buf[0..smith.slice(&source_buf)];
    var br: bits.BitReader = .init(source);
    var tries: usize = 0;
    while (tries < 8) : (tries += 1) {
        if (br.availableBits() == 0) break;
        const result = huffman.decodeSymbol(
            bits.BitReader,
            &br,
            &limit,
            &base,
            &perm,
            range.min,
            alpha,
        );
        if (result) |symbol| {
            try testing.expect(symbol < alpha);
        } else |err| switch (err) {
            error.Truncated, error.BadHuffmanCode => return,
        }
    }
}

/// The framing and tree layers over arbitrary bytes: every refusal is one of
/// the composed names, and every parsed value satisfies the invariant the
/// block layer relies on.
fn fuzzFrameLayers(storage: *Storage, smith: *Smith) anyerror!void {
    var source_buf: [source_max]u8 = undefined;
    const source = source_buf[0..smith.slice(&source_buf)];
    var br: bits.BitReader = .init(source);
    const header = frame.readStreamHeader(bits.BitReader, &br) catch |err| {
        try testing.expect(err == error.BadHeader or err == error.Truncated);
        return;
    };
    try testing.expect(header.level >= 1 and header.level <= 9);
    const magic = frame.readMagic(bits.BitReader, &br) catch |err| {
        try testing.expect(err == error.BadBlockMagic or err == error.Truncated);
        return;
    };
    switch (magic) {
        .end => {
            _ = frame.readCombinedCrc(bits.BitReader, &br) catch |err| {
                try testing.expectEqual(error.Truncated, err);
            };
        },
        .block => {
            const block_header = frame.readBlockHeader(
                bits.BitReader,
                &br,
                header.level,
            ) catch |err| {
                try testing.expect(err == error.BadOrigPtr or err == error.Truncated);
                return;
            };
            try testing.expect(block_header.orig_ptr <=
                common.earlyOrigPtrLimit(header.level));
            const n_in_use = frame.readSymbolMap(
                bits.BitReader,
                &br,
                &storage.one_shot,
            ) catch |err| {
                try testing.expect(err == error.BadSymbolMap or err == error.Truncated);
                return;
            };
            try testing.expect(n_in_use >= 1 and n_in_use <= 256);
            for (1..n_in_use) |i| {
                try testing.expect(storage.one_shot.mtf[i - 1] < storage.one_shot.mtf[i]);
            }
            const counts = frame.readSelectors(bits.BitReader, &br, &storage.one_shot) catch |err| {
                try testing.expect(err == error.BadTreeCount or
                    err == error.BadSelectorCount or
                    err == error.BadSelector or
                    err == error.Truncated);
                return;
            };
            try testing.expect(counts.n_groups >= 2 and counts.n_groups <= 6);
            try testing.expect(counts.n_selectors >= 1);
            for (storage.one_shot.selectors[0..counts.n_selectors]) |selector| {
                try testing.expect(selector < counts.n_groups);
            }
            frame.readCodeLengths(
                bits.BitReader,
                &br,
                &storage.one_shot,
                n_in_use + 2,
                counts.n_groups,
            ) catch |err| {
                try testing.expect(err == error.BadCodeLength or err == error.Truncated);
                return;
            };
            for (0..counts.n_groups) |tree| {
                const lengths = storage.one_shot.len[tree][0 .. n_in_use + 2];
                for (lengths) |length| {
                    try testing.expect(length >= 1 and length <= 20);
                }
                try testing.expect(storage.one_shot.min_lens[tree] >= 1);
                try testing.expect(storage.one_shot.min_lens[tree] <= 20);
            }
        },
    }
}

// ---------------------------------------------------------------------------
// Encoder round trip
// ---------------------------------------------------------------------------

/// The encoder fuzz target's input ceiling: big enough for every RLE1 and
/// Huffman tree-count branch (a 2,048-byte input stays under every level's
/// block threshold, so multi-block boundaries are the oracle's rows).
const encode_input_max: usize = 2048;
/// `maxCompressedLength(encode_input_max)`: the largest encoded buffer.
const encode_out_max: usize = encode.maxCompressedLength(encode_input_max);
/// The bounded encoder workspace: 7.5 MiB, heap-allocated by the test.
const EncodeStorage = struct {
    encode_buf: encode.Buffer = undefined,
    encoded: [encode_out_max + guard_len]u8 = undefined,
    streamed: [encode_out_max + guard_len]u8 = undefined,
    decoded: [encode_input_max + guard_len]u8 = undefined,
};

/// Encode a bounded input at a Smith-chosen level: the one-shot bytes equal a
/// chunked, flushed `Writer`'s bytes; `decode.decompress` recovers the input
/// with the sentinel tail untouched; a run injected into the input exercises
/// RLE1's 4..255 cap and split.
fn fuzzEncodeRoundTrip(storage: *EncodeStorage, smith: *Smith) anyerror!void {
    var raw_buf: [encode_input_max]u8 = undefined;
    const len = smith.slice(&raw_buf);
    // Inject one run of 1..600 equal bytes (a no-op for length 0) so RLE1's
    // count byte and the 255-run split are reached as well as the literal
    // paths.
    if (len > 0) {
        const at = rangeAtMost(smith, 0, len - 1);
        const run = rangeAtMost(smith, 1, @min(len - at, 600));
        fastmem.set(u8, raw_buf[at..][0..run], raw_buf[at]);
    }
    const plain = raw_buf[0..len];
    const level_number: u8 = @intCast(1 + rangeAtMost(smith, 0, 8));
    const level = encode.Level.fromInt(level_number).?;
    const options: encode.Options = .{ .level = level };
    const cap = encode.maxCompressedLength(plain.len);
    try testing.expect(cap <= encode_out_max);

    // One-shot encode into a sentinel-checked cap.
    sentinel.fill(&storage.encoded);
    const n = try encode.compressBuffered(
        plain,
        storage.encoded[0..cap],
        &storage.encode_buf,
        options,
    );
    try testing.expect(n <= cap);
    try sentinel.expect(&storage.encoded, n);
    const encoded = storage.encoded[0..n];

    // Decode the one-shot stream: exact length, sentinel tail untouched.
    sentinel.fill(&storage.decoded);
    const dn = try decode.decompress(encoded, storage.decoded[0..plain.len]);
    try testing.expectEqual(plain.len, dn);
    try testing.expectEqualSlices(u8, plain, storage.decoded[0..dn]);
    try sentinel.expect(&storage.decoded, dn);

    // A Writer fed in Smith-chosen chunks with periodic flushes emits the
    // same bytes; `fixed` writes only what arrives, so its tail is untouched.
    sentinel.fill(&storage.streamed);
    var sink: Io.Writer = .fixed(storage.streamed[0..cap]);
    var w: Writer = .init(&sink, &storage.encode_buf, options);
    var pos: usize = 0;
    while (pos < plain.len) {
        const take = @min(1 + rangeAtMost(smith, 0, 63), plain.len - pos);
        try w.writer.writeAll(plain[pos..][0..take]);
        pos += take;
        if (rangeAtMost(smith, 0, 3) == 0) try w.writer.flush();
    }
    try w.finish();
    try testing.expectEqual(n, sink.end);
    try testing.expectEqualSlices(u8, encoded, storage.streamed[0..sink.end]);
    try sentinel.expect(&storage.streamed, sink.end);
}

const encode_seed = indexSeed(0);
const encode_seeds = [_][]const u8{&encode_seed};

// ---------------------------------------------------------------------------
// Targets registration
// ---------------------------------------------------------------------------

test "bzip2 fuzz: golden corpus" {
    try testing.fuzz({}, fuzzGoldenCorpus, .{ .corpus = &corpus_seeds });
}

test "bzip2 fuzz: truncation ladder" {
    const storage = try testing.allocator.create(Storage);
    defer testing.allocator.destroy(storage);
    try testing.fuzz(storage, fuzzTruncation, .{ .corpus = &corpus_seeds });
}

test "bzip2 fuzz: corruption and reader differential" {
    const storage = try testing.allocator.create(Storage);
    defer testing.allocator.destroy(storage);
    try testing.fuzz(storage, fuzzCorruption, .{ .corpus = &stream_seeds });
}

test "bzip2 fuzz: reader machinery" {
    const storage = try testing.allocator.create(Storage);
    defer testing.allocator.destroy(storage);
    try testing.fuzz(storage, fuzzReaderMachinery, .{ .corpus = &corpus_seeds });
}

// C:bzlib.c:824-849. The fixture has two 13-byte blocks in one stream.
// Replay the target with one-byte input chunks. Smith stores each choice as a u64.
fn replayTwoBlocks(comptime ops: []const u8) !void {
    const index = 5;
    try testing.expectEqualSlices(u8, &golden.hello_world_two_blocks, vectors[index].stream);
    const header = u64Le(index) ++ u64Le(0) ++ u64Le(@divExact(ops.len, 16) - 1);
    const seed = header ++ ops[0..ops.len].*;
    var smith: Smith = .{ .in = &seed };
    const storage = try testing.allocator.create(Storage);
    defer testing.allocator.destroy(storage);
    try fuzzReaderMachinery(storage, &smith);
    try testing.expectEqual(0, smith.in.?.len);
}

fn readerRequest(comptime op: ReaderOp, comptime n: u32) [16]u8 {
    return u64Le(@backingInt(op)) ++ u64Le(n - 1);
}

test "bzip2 reader model: peek across two blocks" {
    try replayTwoBlocks(&readerRequest(.peek, 14));
}

test "bzip2 reader model: take across the last byte of a block" {
    try replayTwoBlocks(&(readerRequest(.take, 12) ++ readerRequest(.take, 2)));
}

test "bzip2 reader model: short discard leaves the second block intact" {
    try replayTwoBlocks(&(readerRequest(.discard, 14) ++ readerRequest(.take, 13)));
}

test "bzip2 reader model: discard can span buffered bytes and one more block" {
    try replayTwoBlocks(&(readerRequest(.peek, 13) ++ readerRequest(.discard, 14)));
}

test "bzip2 fuzz: amplification caps" {
    const storage = try testing.allocator.create(Storage);
    defer testing.allocator.destroy(storage);
    try testing.fuzz(storage, fuzzAmplification, .{ .corpus = &stream_seeds });
}

test "bzip2 fuzz: bit reader" {
    try testing.fuzz({}, fuzzBits, .{ .corpus = &stream_seeds });
}

test "bzip2 fuzz: huffman bounds" {
    try testing.fuzz({}, fuzzHuffman, .{ .corpus = &stream_seeds });
}

test "bzip2 fuzz: frame and tree layers" {
    const storage = try testing.allocator.create(Storage);
    defer testing.allocator.destroy(storage);
    try testing.fuzz(storage, fuzzFrameLayers, .{ .corpus = &stream_seeds });
}

test "bzip2 fuzz: encode round trip" {
    const storage = try testing.allocator.create(EncodeStorage);
    defer testing.allocator.destroy(storage);
    try testing.fuzz(storage, fuzzEncodeRoundTrip, .{ .corpus = &encode_seeds });
}
