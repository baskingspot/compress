//! brotli (RFC 7932) encoder at the reference's `q0` through `q11` classes:
//! the two fragment compressors (q0/q1), the quickly hasher's static and
//! trivial emissions (q2/q3), the greedy block-splitting stack (q4-q9), and
//! the optimal-parse zopfli stack (q10/q11), all in `encode_high.zig` for
//! q4+. The one-shot `compress` is byte-identical to the pinned reference
//! CLI's file form at every implemented quality (window sized to the input);
//! `Writer.zig` is the streaming form.
//!
//! Ported from google/brotli v1.2.0 `c/enc/encode.c`, `c/enc/brotli_bit_stream.c`,
//! `c/enc/command.h`, and `c/enc/entropy_encode.c` (`THIRD_PARTY.md`); the C
//! is the port source of record (the Go port diverges below q5).
//!
//! Format: docs/specs/rfc7932-brotli.txt. API: README.md.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const fastmem = @import("fastmem");

const repeat = @import("../repeat.zig");
const decode = @import("decode.zig");
const bits_mod = @import("encode_bits.zig");
const fragment = @import("encode_fragment.zig");
const fragment_two_pass = @import("encode_fragment_two_pass.zig");
const high = @import("encode_high.zig");
const huffman = @import("encode_huffman.zig");
const math = @import("encode_math.zig");
const params = @import("encode_params.zig");
const static_tables = @import("encode_static_data.zig");
const golden = @import("golden.zig");

/// The matcher: the q3 hasher, the greedy scan, and the command record.
pub const match = @import("encode_match.zig");

/// The reference's `MAX_NUM_DELAYED_SYMBOLS`: below the block-split
/// qualities, the encoder buffers at most this many literals-and-commands
/// before flushing a meta-block.
pub const max_num_delayed_symbols = 0x2FFF;

/// The reference's `MAX_SIMPLE_DISTANCE_ALPHABET_SIZE`: the distance
/// histogram's scan length (NPOSTFIX 0, NDIRECT 0, the 62-bit large-window
/// maximum) — the reference scans 140 entries and declares 64.
pub const max_simple_distance_alphabet_size = 140;

/// §4's distance alphabet at NPOSTFIX 0 and NDIRECT 0:
/// `16 + NDIRECT + (48 << NPOSTFIX)`.
pub const distance_alphabet_size = 16 + 48;

/// The one-shot encoder's errors.
pub const Error = error{
    /// `target` cannot hold the stream.
    BufferTooSmall,
    /// A `q4`-`q11` level needs `Options.allocator`.
    AllocatorRequired,
    /// A `q4`-`q11` working allocation failed.
    OutOfMemory,
};

/// The compression classes this encoder implements, named by the
/// reference's quality numbers. A tag is present only when its class is
/// ported and pinned.
pub const Level = enum(u8) {
    /// The one-pass fragment compressor (a snappy adaptation).
    @"0" = 0,
    /// The two-pass fragment compressor.
    @"1" = 1,
    /// The quickly hasher with precomputed static entropy codes and the
    /// shallow static-dictionary lookup.
    @"2" = 2,
    /// The quickly hasher with fresh trivial trees.
    @"3" = 3,
    /// The quickly hasher with greedy block splitting.
    @"4" = 4,
    @"5" = 5,
    @"6" = 6,
    @"7" = 7,
    @"8" = 8,
    @"9" = 9,
    /// The optimal-parse encoder: H10, zopfli with one candidate, the HQ
    /// block splitter and clustered context maps.
    @"10" = 10,
    /// The optimal-parse encoder with five candidates, two zopfli passes,
    /// and the 10-iteration splitter.
    @"11" = 11,

    /// The level for a numeric quality, or `null` when this encoder does not
    /// implement it. Use this at a boundary where the number comes from
    /// outside the type system; a literal needs no conversion.
    pub fn fromInt(number: u8) ?Level {
        return std.enums.fromInt(Level, number);
    }
};

/// `compress`, `Writer.init`, and `Writer.streamAll` options.
// ast-grep-ignore: public-struct-field-default -- options bag: call sites override one knob
pub const Options = struct {
    /// The compression class. `.{}` is quality 3.
    level: Level = .@"3",
    /// The working allocator for `q4`-`q11`; `q0`-`q3` allocate nothing and
    /// ignore it. Required at `q4`-`q11` (`error.AllocatorRequired`).
    // ast-grep-ignore: public-struct-field-default -- optional allocator: null is the q0-q3 default
    allocator: ?Allocator = null,
};

/// Re-exported from the bit layer.
pub const EmitError = bits_mod.EmitError;
pub const Sink = bits_mod.Sink;
pub const BitWriter = bits_mod.BitWriter;
pub const storeWindowBits = bits_mod.storeWindowBits;
const encodeMlen = bits_mod.encodeMlen;

/// The largest stream `compress` can write for an `input_len`-byte input:
/// the q3 class's worst case, not §11.1's trivial-compressor bound.
///
/// Every meta-block is either stored uncompressed or kept compressed only
/// when it is no more than four bytes larger than its input (`encode.c`'s
/// `bytes + 4 < (*storage_ix >> 3)` rollback rule), so a meta-block costs at
/// most five bytes of header beyond its input. Every meta-block but the last
/// holds at least one full 16 KiB input block, so an `N`-byte input has at
/// most `1 + (N >> 14)` meta-blocks; add the one-byte stream header and the
/// one-byte empty final block. §11.1's `N + 3 * (N >> 16) + 5` is the
/// *trivial* compressor's bound (64 KiB blocks, a 3-byte header each) and is
/// too small for this class: `brotli -q 3` emits `N + 11` on a 128 KiB
/// adversarial input.
pub fn maxCompressedLength(input_len: usize) usize {
    return input_len + 5 * (input_len >> 14) + 7;
}

/// One-shot encode: one stream, header through last byte. `target` is a cap;
/// the return value is the compressed length. Nothing is allocated, and no
/// byte past the returned length is written.
///
/// Byte-identical to the pinned reference CLI's file form at `brotli -q 3`
/// with the window sized to the input (the CLI's own automatic-window rule),
/// and to the reference library's one-shot at the same quality and window.
/// The one divergence is the empty input: the reference *library* returns the
/// two-byte `06` shortcut, while the CLI's file form (the pin) writes the
/// window header plus the empty last meta-block.
///
/// Stack: the 256-KiB bucket table, the delayed-command buffer, and the
/// tree-build scratch are comptime locals — about 550 KiB. Give encoding
/// threads 1 MiB or more.
pub fn compress(source: []const u8, target: []u8, options: Options) Error!usize {
    switch (options.level) {
        .@"0" => return fragment.compress(source, target),
        .@"1" => return fragment_two_pass.compress(source, target),
        .@"2" => return compressCore(source, target, windowBitsFor(source.len), .q2),
        .@"3" => return compressCore(source, target, windowBitsFor(source.len), .q3),
        .@"4" => return compressHigh(source, target, options, 4),
        .@"5" => return compressHigh(source, target, options, 5),
        .@"6" => return compressHigh(source, target, options, 6),
        .@"7" => return compressHigh(source, target, options, 7),
        .@"8" => return compressHigh(source, target, options, 8),
        .@"9" => return compressHigh(source, target, options, 9),
        .@"10" => return compressHigh(source, target, options, 10),
        .@"11" => return compressHigh(source, target, options, 11),
    }
}

/// The q4-q9 one-shot: allocate the setup state from the caller's
/// allocator, write the stream header, walk the CLI's input-block cadence,
/// and free before returning.
fn compressHigh(
    source: []const u8,
    target: []u8,
    options: Options,
    quality: u4,
) Error!usize {
    const allocator = options.allocator orelse return error.AllocatorRequired;
    const lgwin = windowBitsFor(source.len);
    const size_hint = @min(source.len, @as(usize, 1) << 30);
    var state = high.HighState.init(
        allocator,
        quality,
        lgwin,
        size_hint,
        BitWriter.init(.{ .slice = target }),
        .{ .flat = source },
    ) catch return error.OutOfMemory;
    defer state.deinit();
    storeWindowBits(&state.writer, lgwin) catch |err| return oneShotError(err);
    state.run(source.len) catch |err| return highOneShotError(err);
    assert(state.writer.pending_len == 0);
    return state.writer.bytePos();
}

fn compressCore(
    source: []const u8,
    target: []u8,
    lgwin: u6,
    mode: match.Mode,
) Error!usize {
    var hash: [bucket_entries]u32 = undefined;
    var command_buffer: [max_commands]match.Command = undefined;
    var scratch: Scratch = undefined;
    const matcher: match.Matcher = .init(
        .{ .buckets = &hash, .mode = mode, .dict_counters = .zero },
        .{ .bytes = source, .mask = std.math.maxInt(usize) },
        lgwin,
    );
    var state: State = .init(
        matcher,
        .init(&command_buffer),
        .init(.{ .slice = target }),
        &scratch,
        maxMetablockSize(lgwin),
    );
    state.matcher.hasher.init();
    storeWindowBits(&state.writer, lgwin) catch |err| return oneShotError(err);
    state.run(source.len) catch |err| return oneShotError(err);
    assert(state.writer.pending_len == 0);
    return state.writer.bytePos();
}

/// Narrow the emission's error set to the one-shot's: the slice sink has no
/// output to fail, so `WriteFailed` cannot be raised here.
fn oneShotError(err: EmitError) Error {
    return switch (err) {
        error.BufferTooSmall => error.BufferTooSmall,
        error.WriteFailed => unreachable,
    };
}

fn highOneShotError(err: high.HighError) Error {
    return switch (err) {
        error.BufferTooSmall => error.BufferTooSmall,
        error.WriteFailed => unreachable,
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// The delayed-command buffer's cap: the reference flushes at
/// `max_num_delayed_symbols` symbols, and one 16-KiB input block can add at
/// most one command per four bytes (every match is at least four bytes long)
/// on top of that, plus the flush's insert-only command.
pub const max_commands = max_num_delayed_symbols + (1 << 14) / 4 + 1;

/// The reference's `MaxHashTableSize`-independent `H3` bucket count: the
/// table is always `1 << 16` entries, whatever the input's size.
pub const bucket_entries = match.bucket_size;

/// The CLI's automatic window (`c/tools/brotli.c`), re-exported.
pub const windowBitsFor = params.windowBitsFor;

/// The reference's `MaxMetablockSize`, re-exported.
pub const maxMetablockSize = params.maxMetablockSize;

/// The 16-KiB input block size, re-exported.
pub const input_block_size = params.input_block_size;

// ---------------------------------------------------------------------------
// The tree-build scratch
// ---------------------------------------------------------------------------

/// The per-meta-block scratch: the three histograms, the three depth/bit
/// tables, the builder's node pool, and the code-length serialization.
pub const Scratch = struct {
    literal_histo: [256]u32,
    command_histo: [704]u32,
    distance_histo: [max_simple_distance_alphabet_size]u32,
    literal_depth: [256]u8,
    literal_bits: [256]u16,
    command_depth: [704]u8,
    command_bits: [704]u16,
    distance_depth: [max_simple_distance_alphabet_size]u8,
    distance_bits: [max_simple_distance_alphabet_size]u16,
    /// The builder's node pool (`MAX_HUFFMAN_TREE_SIZE`).
    tree: [2 * 704 + 1]huffman.Node,
    /// §3.5's run-length serialization of a depth sequence.
    emit: huffman.EmitScratch = undefined,
};

// ---------------------------------------------------------------------------
// The stream state and the driver
// ---------------------------------------------------------------------------

/// One stream's encoder state: the reference's `BrotliEncoderState` reduced
/// to what the q3 class reads. The one-shot drives it over the input itself;
/// `Writer.zig` drives it over a ring.
pub const State = struct {
    matcher: match.Matcher,
    commands: match.Commands,
    /// The distance ring at the last meta-block boundary: an uncompressed
    /// meta-block's symbols never execute, so the ring rolls back
    /// (the reference's `saved_dist_cache_`).
    saved_dist_cache: [4]i32,
    /// The bit writer. It lives by value here so neither driver has to keep
    /// a self-pointer honest across a move.
    writer: BitWriter,
    scratch: *Scratch,
    /// The input's absolute size: one past the last byte written.
    input_pos: usize,
    /// One past the last position the matcher has seen.
    last_processed_pos: usize,
    /// The start of the pending meta-block.
    last_flush_pos: usize,
    /// The largest meta-block this window can emit.
    max_metablock_size: usize,
    /// The pending meta-block's histogram totalled counts, filled by
    /// `buildHistograms` for q2's fast tree builder.
    literals_count: usize,
    commands_count: usize,
    distances_count: usize,

    /// A stream state at position zero, with the §4 distance-ring seed.
    pub fn init(
        matcher: match.Matcher,
        commands: match.Commands,
        writer: BitWriter,
        scratch: *Scratch,
        max_metablock_size: usize,
    ) State {
        return .{
            .matcher = matcher,
            .commands = commands,
            .saved_dist_cache = .{ 4, 11, 15, 16 },
            .writer = writer,
            .scratch = scratch,
            .input_pos = 0,
            .last_processed_pos = 0,
            .last_flush_pos = 0,
            .max_metablock_size = max_metablock_size,
            .literals_count = 0,
            .commands_count = 0,
            .distances_count = 0,
        };
    }

    /// The reference's `RemainingInputBlockSize`: how much input the matcher
    /// can still take before the current block is full.
    pub fn remainingInputBlock(self: *const State) usize {
        const delta = self.input_pos - self.last_processed_pos;
        if (delta >= input_block_size) return 0;
        return input_block_size - delta;
    }

    /// Feed `len` bytes of input, which the caller has already made visible
    /// in the window, and run the reference's `EncodeData` when it would:
    /// on a full input block, on `force_flush`, or at the stream's end.
    pub fn feed(self: *State, len: usize, is_last: bool, force_flush: bool) EmitError!void {
        self.input_pos += len;
        if (is_last or force_flush or self.remainingInputBlock() == 0) {
            try self.encodeData(is_last, force_flush);
        }
    }

    /// The reference's `EncodeData`: run the matcher over the input since the
    /// last call, then either merge the symbols into the pending meta-block
    /// or flush it.
    fn encodeData(self: *State, is_last: bool, force_flush: bool) EmitError!void {
        const bytes = self.input_pos - self.last_processed_pos;
        if (bytes == 0 and self.input_pos == 0) {
            // No input has been processed at all (the reference's `!data`):
            // the empty stream's last meta-block, byte-aligned.
            if (is_last) try self.emitEmpty();
            return;
        }
        if (bytes != 0) {
            // The reference's order, which is load-bearing: the hasher
            // stitches the *unadvanced* position first (its three bytes
            // belong to the previous block's tail, and they are the only
            // stores that can reach the last bytes of a block), then the
            // last command extends into the new input, and only then does
            // the matcher run over the reduced range.
            self.matcher.hasher.stitch(self.matcher.window, self.last_processed_pos, bytes);
            var position = self.last_processed_pos;
            var remaining = bytes;
            if (self.commands.len != 0 and self.commands.last_insert_len == 0) {
                self.extendLastCommand(&remaining, &position);
            }
            self.matcher.findReferences(position, remaining, &self.commands);
        }
        const max_length = self.max_metablock_size;
        const max_literals = max_length / 8;
        const max_commands_ = max_length / 8;
        const processed_bytes = self.input_pos - self.last_flush_pos;
        const next_input_fits = processed_bytes + input_block_size <= max_length;
        const should_flush = self.commands.literals + self.commands.len >= max_num_delayed_symbols;
        if (!is_last and !force_flush and !should_flush and next_input_fits and
            self.commands.literals < max_literals and self.commands.len < max_commands_)
        {
            // Merge with the next input block; everything happens later.
            self.last_processed_pos = self.input_pos;
            return;
        }
        if (self.commands.last_insert_len > 0) {
            assert(self.commands.len < self.commands.buffer.len);
            match.initInsertCommand(
                self.commands.last_insert_len,
                &self.commands.buffer[self.commands.len],
            );
            self.commands.len += 1;
            self.commands.literals += self.commands.last_insert_len;
            self.commands.last_insert_len = 0;
        }
        if (!is_last and self.input_pos == self.last_flush_pos) return;
        const metablock_size = self.input_pos - self.last_flush_pos;
        try self.writeMetaBlock(metablock_size, is_last);
        self.last_flush_pos = self.input_pos;
        self.last_processed_pos = self.input_pos;
        self.commands.reset();
        self.saved_dist_cache = self.matcher.dist_cache;
    }

    /// The one-shot's chunk walk: feed the input in the reference's 16-KiB
    /// blocks, ending with the last one (an empty input is one empty feed).
    /// The pin is the CLI's *file form*, which reads through a
    /// `kFileBufferSize` (512 KiB) buffer and calls the streaming encoder
    /// with PROCESS until a read hits end-of-file, then FINISH. A read that
    /// returns exactly the requested count does not hit EOF, so an input
    /// whose size is a positive multiple of 512 KiB is processed to its last
    /// byte as non-final, and the stream ends with the empty
    /// ISLAST+ISLASTEMPTY meta-block — one byte more than the reference
    /// *library*'s one-shot (`BrotliEncoderCompress`), which hands the whole
    /// input to FINISH and puts ISLAST on the last data meta-block. The CLI
    /// is the pin (the oracle compares against it); the divergence is
    /// recorded in the README and AGENTS.md.
    fn run(self: *State, total: usize) EmitError!void {
        const cli_read_buffer = 1 << 19;
        const final_chunk_is_last = total == 0 or total % cli_read_buffer != 0;
        var pos: usize = 0;
        while (true) {
            const room = self.remainingInputBlock();
            assert(room != 0);
            const copy = @min(room, total - pos);
            pos += copy;
            try self.feed(copy, final_chunk_is_last and pos == total, false);
            if (pos == total) break;
        }
        if (!final_chunk_is_last) try self.feed(0, true, false);
    }

    /// The reference's `WriteMetaBlockInternal`: the compressed form when it
    /// is worth it, the uncompressed form otherwise, and the sizing pass that
    /// decides — every form runs once as a counter and once for real, so the
    /// target's room is known before the first byte of the meta-block lands.
    fn writeMetaBlock(self: *State, bytes: usize, is_last: bool) EmitError!void {
        if (bytes == 0) {
            // The empty last meta-block: ISLAST and ISLASTEMPTY, byte-aligned.
            try self.writer.writeBits(3, 2);
            try self.writer.byteAlign();
            return;
        }
        if (!self.shouldCompress(bytes)) {
            self.matcher.dist_cache = self.saved_dist_cache;
            try self.emitChecked(bytes, is_last, storeUncompressed);
            return;
        }
        self.buildHistograms();
        const mark = self.writer.mark();
        const sink = self.writer.sink;
        self.writer.sink = .{ .count = {} };
        try self.storeCompressed(bytes, is_last);
        const compressed_bits = self.writer.bit_pos - mark.bit_pos;
        self.writer.restore(mark);
        self.writer.sink = sink;
        const compressed_bytes = (mark.bit_pos % 8 + compressed_bits) / 8;
        if (bytes + 4 < compressed_bytes) {
            // The compressed form does not pay; the reference restores the
            // distance ring and stores the bytes.
            self.matcher.dist_cache = self.saved_dist_cache;
            try self.emitChecked(bytes, is_last, storeUncompressed);
            return;
        }
        if (sink.room(mark.written)) |room| {
            if (compressed_bytes > room) return error.BufferTooSmall;
        }
        try self.storeCompressed(bytes, is_last);
    }

    /// The reference's `WriteMetaBlockInternal` dispatch: q2's fast static
    /// emission or q3's trivial emission.
    fn storeCompressed(self: *State, bytes: usize, is_last: bool) EmitError!void {
        switch (self.matcher.hasher.mode) {
            .q2 => try self.storeFast(bytes, is_last),
            .q3 => try self.storeTrivial(bytes, is_last),
        }
    }

    /// Emit one meta-block form only when the target has room for it: the
    /// form runs once as a counter, then for real.
    fn emitChecked(
        self: *State,
        bytes: usize,
        is_last: bool,
        comptime emit: fn (*State, usize, bool) EmitError!void,
    ) EmitError!void {
        const mark = self.writer.mark();
        const sink = self.writer.sink;
        self.writer.sink = .{ .count = {} };
        try emit(self, bytes, is_last);
        const bits = self.writer.bit_pos - mark.bit_pos;
        self.writer.restore(mark);
        self.writer.sink = sink;
        const emitted_bytes = (mark.bit_pos % 8 + bits) / 8;
        if (sink.room(mark.written)) |room| {
            if (emitted_bytes > room) return error.BufferTooSmall;
        }
        try emit(self, bytes, is_last);
    }

    /// The empty stream's last meta-block: ISLAST and ISLASTEMPTY, then the
    /// zero fill — sized before it is written, like every other meta-block.
    fn emitEmpty(self: *State) EmitError!void {
        const mark = self.writer.mark();
        const sink = self.writer.sink;
        self.writer.sink = .{ .count = {} };
        try self.writer.writeBits(3, 2);
        try self.writer.byteAlign();
        const bits = self.writer.bit_pos - mark.bit_pos;
        self.writer.restore(mark);
        self.writer.sink = sink;
        const emitted_bytes = (mark.bit_pos % 8 + bits) / 8;
        if (sink.room(mark.written)) |room| {
            if (emitted_bytes > room) return error.BufferTooSmall;
        }
        try self.writer.writeBits(3, 2);
        try self.writer.byteAlign();
    }

    /// The reference's `ExtendLastCommand`: a copy whose match continues
    /// into the new input absorbs the continuation into its own length,
    /// instead of a new command starting mid-match. This is what makes a
    /// block boundary invisible to a match that spans it.
    fn extendLastCommand(self: *State, bytes: *usize, position: *usize) void {
        const last = &self.commands.buffer[self.commands.len - 1];
        const max_backward_distance = (@as(u64, 1) << self.matcher.lgwin) - 16;
        const last_copy_len: u64 = last.copy_len;
        const copy_start = self.last_processed_pos -% last_copy_len;
        const max_distance = @min(copy_start, max_backward_distance);
        const cmd_dist: u64 = @intCast(self.matcher.dist_cache[0]);
        const distance_code = restoreDistanceCode(last.*);
        if (distance_code < 16 or distance_code - 15 == cmd_dist) {
            if (cmd_dist <= max_distance) {
                while (bytes.* != 0 and
                    self.matcher.window.at(position.*) ==
                        self.matcher.window.at(position.* - @as(usize, @intCast(cmd_dist))))
                {
                    last.copy_len += 1;
                    last.copy_len_code += 1;
                    bytes.* -= 1;
                    position.* += 1;
                }
            }
            // The length code describes the produced length, so it must be
            // recomputed for the extended copy.
            last.cmd_prefix = match.lengthCode(
                last.insert_len,
                last.copy_len_code,
                (last.dist_prefix & 0x3FF) == 0,
            );
        }
    }

    /// The reference's `CommandRestoreDistanceCode` at NPOSTFIX 0 and
    /// NDIRECT 0: the intermediate distance code (a short code, or the
    /// distance plus 15). The decoder's §4 reconstruction adds 1 to the
    /// offset-and-extra sum; this adds the 16 short codes instead, which is
    /// the intermediate-code convention `ComputeDistanceCode` returns.
    fn restoreDistanceCode(cmd: match.Command) usize {
        const dcode = cmd.dist_prefix & 0x3FF;
        if (dcode < 16) return dcode;
        const nbits = cmd.dist_prefix >> 10;
        const hcode = dcode - 16;
        const offset = ((@as(u32, 2) + (hcode & 1)) << @intCast(nbits)) - 4;
        return offset + cmd.dist_extra + 16;
    }

    /// The reference's `ShouldCompress`: an entropy sample of literal-only
    /// meta-blocks refuses data that will not shrink.
    fn shouldCompress(self: *State, bytes: usize) bool {
        if (bytes <= 2) return false;
        if (self.commands.len < (bytes >> 8) + 2) {
            const literals: f64 = @floatFromInt(self.commands.literals);
            const byte_count: f64 = @floatFromInt(bytes);
            if (literals > 0.99 * byte_count) {
                var literal_histo: [256]u32 = @splat(0);
                const sample_rate = 13;
                const inv_sample_rate = 1.0 / 13.0;
                const min_entropy = 7.92;
                const bit_cost_threshold = byte_count * min_entropy * inv_sample_rate;
                const samples = (bytes + sample_rate - 1) / sample_rate;
                var pos = self.last_flush_pos;
                for (0..samples) |_| {
                    literal_histo[self.matcher.window.at(pos)] += 1;
                    pos += sample_rate;
                }
                if (math.bitsEntropy(&literal_histo) > bit_cost_threshold) return false;
            }
        }
        return true;
    }

    /// The reference's `BuildHistograms`: count the literals, commands, and
    /// distance symbols the pending meta-block emits.
    fn buildHistograms(self: *State) void {
        const scratch = self.scratch;
        fastmem.set(u32, &scratch.literal_histo, 0);
        fastmem.set(u32, &scratch.command_histo, 0);
        fastmem.set(u32, &scratch.distance_histo, 0);
        var pos = self.last_flush_pos;
        var literals: usize = 0;
        var commands: usize = 0;
        var distances: usize = 0;
        for (self.commands.buffer[0..self.commands.len]) |cmd| {
            scratch.command_histo[cmd.cmd_prefix] += 1;
            commands += 1;
            literals += cmd.insert_len;
            var remaining = cmd.insert_len;
            while (remaining != 0) : (remaining -= 1) {
                scratch.literal_histo[self.matcher.window.at(pos)] += 1;
                pos += 1;
            }
            pos += cmd.copy_len;
            if (cmd.copy_len != 0 and cmd.cmd_prefix >= 128) {
                scratch.distance_histo[cmd.dist_prefix & 0x3FF] += 1;
                distances += 1;
            }
        }
        self.literals_count = literals;
        self.commands_count = commands;
        self.distances_count = distances;
    }

    /// §9.2's compressed meta-block header.
    fn storeCompressedHeader(
        w: *BitWriter,
        is_last: bool,
        length: usize,
    ) EmitError!void {
        try w.writeBits(@intFromBool(is_last), 1);
        if (is_last) try w.writeBits(0, 1);
        const mlen = encodeMlen(length);
        try w.writeBits(mlen.nibbles, 2);
        try w.writeBits(mlen.bits, mlen.nbits);
        if (!is_last) try w.writeBits(0, 1);
    }

    /// §9.2 — `BrotliStoreMetaBlockTrivial`: the minimal header's 13 zero
    /// bits (NBLTYPES 1/1/1, NPOSTFIX 0, NDIRECT 0, one context mode,
    /// NTREESL/NTREESD 1), then three fresh trees, then the data.
    fn storeTrivial(self: *State, bytes: usize, is_last: bool) EmitError!void {
        try storeCompressedHeader(&self.writer, is_last, bytes);
        try self.writer.writeBits(0, 13);
        const scratch = self.scratch;
        try huffman.buildAndStoreHuffmanTree(
            BitWriter,
            &self.writer,
            &scratch.literal_histo,
            256,
            &scratch.tree,
            &scratch.literal_depth,
            &scratch.literal_bits,
            &scratch.emit,
        );
        try huffman.buildAndStoreHuffmanTree(
            BitWriter,
            &self.writer,
            &scratch.command_histo,
            704,
            &scratch.tree,
            &scratch.command_depth,
            &scratch.command_bits,
            &scratch.emit,
        );
        try huffman.buildAndStoreHuffmanTree(
            BitWriter,
            &self.writer,
            &scratch.distance_histo,
            distance_alphabet_size,
            &scratch.tree,
            &scratch.distance_depth,
            &scratch.distance_bits,
            &scratch.emit,
        );
        try self.storeData();
        if (is_last) try self.writer.byteAlign();
    }

    /// §9.2 — `BrotliStoreMetaBlockFast` (q2): the static command and
    /// distance trees up to 128 commands, and fresh fast trees above. The
    /// literal tree is the fast builder at max_bits 8 in both branches; the
    /// fresh branch uses 10 for commands and 6 for distances (the 64-symbol
    /// distance alphabet's width).
    fn storeFast(self: *State, bytes: usize, is_last: bool) EmitError!void {
        const w = &self.writer;
        const scratch = self.scratch;
        try storeCompressedHeader(w, is_last, bytes);
        try w.writeBits(0, 13);
        if (self.commands.len <= 128) {
            try huffman.buildAndStoreHuffmanTreeFast(
                BitWriter,
                w,
                &scratch.literal_histo,
                self.literals_count,
                8,
                &scratch.literal_depth,
                &scratch.literal_bits,
                &scratch.tree,
            );
            try huffman.storeStaticCommandHuffmanTree(BitWriter, w);
            try huffman.storeStaticDistanceHuffmanTree(BitWriter, w);
            try self.storeDataWith(
                &scratch.literal_depth,
                &scratch.literal_bits,
                &static_tables.static_command_code_depth,
                &static_tables.static_command_code_bits,
                &static_tables.static_distance_code_depth,
                &static_tables.static_distance_code_bits,
            );
        } else {
            try huffman.buildAndStoreHuffmanTreeFast(
                BitWriter,
                w,
                &scratch.literal_histo,
                self.literals_count,
                8,
                &scratch.literal_depth,
                &scratch.literal_bits,
                &scratch.tree,
            );
            try huffman.buildAndStoreHuffmanTreeFast(
                BitWriter,
                w,
                &scratch.command_histo,
                self.commands_count,
                10,
                &scratch.command_depth,
                &scratch.command_bits,
                &scratch.tree,
            );
            try huffman.buildAndStoreHuffmanTreeFast(
                BitWriter,
                w,
                &scratch.distance_histo,
                self.distances_count,
                6,
                &scratch.distance_depth,
                &scratch.distance_bits,
                &scratch.tree,
            );
            try self.storeData();
        }
        if (is_last) try w.byteAlign();
    }

    /// The reference's `StoreDataWithHuffmanCodes`: per command, the symbol
    /// and the extra bits, then the literals, then the distance — §10's
    /// decode order exactly.
    fn storeData(self: *State) EmitError!void {
        const scratch = self.scratch;
        try self.storeDataWith(
            &scratch.literal_depth,
            &scratch.literal_bits,
            &scratch.command_depth,
            &scratch.command_bits,
            &scratch.distance_depth,
            &scratch.distance_bits,
        );
    }

    fn storeDataWith(
        self: *State,
        lit_depth: []const u8,
        lit_bits: []const u16,
        cmd_depth: []const u8,
        cmd_bits: []const u16,
        dist_depth: []const u8,
        dist_bits: []const u16,
    ) EmitError!void {
        const w = &self.writer;
        var pos = self.last_flush_pos;
        for (self.commands.buffer[0..self.commands.len]) |cmd| {
            const cmd_code = cmd.cmd_prefix;
            const cmd_d = cmd_depth[cmd_code];
            try w.writeBits(cmd_bits[cmd_code], @intCast(cmd_d));
            try storeCommandExtra(w, cmd);
            var remaining = cmd.insert_len;
            while (remaining != 0) : (remaining -= 1) {
                const literal = self.matcher.window.at(pos);
                const lit_d = lit_depth[literal];
                try w.writeBits(lit_bits[literal], @intCast(lit_d));
                pos += 1;
            }
            pos += cmd.copy_len;
            if (cmd.copy_len != 0 and cmd.cmd_prefix >= 128) {
                const dist_code = cmd.dist_prefix & 0x3FF;
                const dist_extra_bits = cmd.dist_prefix >> 10;
                const dist_d = dist_depth[dist_code];
                try w.writeBits(dist_bits[dist_code], @intCast(dist_d));
                try w.writeBits(cmd.dist_extra, @intCast(dist_extra_bits));
            }
        }
    }

    /// §9.2 — `BrotliStoreUncompressedMetaBlock`: ISUNCOMPRESSED can never
    /// sit on an ISLAST meta-block, so a final uncompressed block is
    /// followed by the empty ISLAST+ISLASTEMPTY pair. The skipped bits are
    /// zero-filled.
    fn storeUncompressed(self: *State, bytes: usize, is_last: bool) EmitError!void {
        const w = &self.writer;
        try w.writeBits(0, 1);
        const mlen = encodeMlen(bytes);
        try w.writeBits(mlen.nibbles, 2);
        try w.writeBits(mlen.bits, mlen.nbits);
        try w.writeBits(1, 1);
        try w.byteAlign();
        var pos = self.last_flush_pos;
        var remaining = bytes;
        while (remaining != 0) : (remaining -= 1) {
            try w.writeBits(self.matcher.window.at(pos), 8);
            pos += 1;
        }
        if (is_last) {
            try w.writeBits(3, 2);
            try w.byteAlign();
        }
    }
};

/// The reference's `StoreCommandExtra`: the insert and copy extra bits, as
/// one field (insert bits low).
fn storeCommandExtra(w: *BitWriter, cmd: match.Command) EmitError!void {
    const copy_len_code = cmd.copy_len_code;
    const inscode = match.insertLengthCode(cmd.insert_len);
    const copycode = match.copyLengthCode(copy_len_code);
    const ins_extra_bits = insert_extra[inscode];
    const ins_extra_value = cmd.insert_len - insert_base[inscode];
    const copy_extra_value = copy_len_code - copy_base[copycode];
    const bits = (@as(u64, copy_extra_value) << ins_extra_bits) | ins_extra_value;
    try w.writeBits(bits, @as(u6, ins_extra_bits) + copy_extra[copycode]);
}

/// §5's insert-length bases, shared with the emission.
const insert_base = match.insert_base;
const insert_extra = match.insert_extra;
const copy_base = match.copy_base;
const copy_extra = match.copy_extra;

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// Encode `source`, decode the stream through the one-shot decoder, and
/// expect identity, with the sentinel rule on the target: the cap is exact,
/// and the byte past the returned length must be untouched.
fn roundTripLevel(level: Level, source: []const u8) !void {
    const cap = maxCompressedLength(source.len);
    const target = try testing.allocator.alloc(u8, cap + 1);
    defer testing.allocator.free(target);
    fastmem.set(u8, target, 0xA5);
    const written = try compress(source, target, .{
        .level = level,
        .allocator = testing.allocator,
    });
    try testing.expect(written <= cap);
    try testing.expectEqual(@as(u8, 0xA5), target[written]);
    const plain = try testing.allocator.alloc(u8, source.len + 1);
    defer testing.allocator.free(plain);
    fastmem.set(u8, plain, 0xA5);
    const decoded = try decode.decompress(target[0..written], plain[0..source.len]);
    try testing.expectEqual(source.len, decoded);
    try testing.expectEqualSlices(u8, source, plain[0..decoded]);
    try testing.expectEqual(@as(u8, 0xA5), plain[decoded]);
}

test "the empty input is the window header plus the empty last meta-block" {
    // The pinned CLI's file form on an empty file: q2/q3 WBITS 10, ISLAST
    // and ISLASTEMPTY, zero fill — `a1 01`; q0/q1 force WBITS 18 — `33`.
    var target: [8]u8 = @splat(0);
    var written = try compress("", &target, .{});
    try testing.expectEqualSlices(u8, &.{ 0xa1, 0x01 }, target[0..written]);
    written = try compress("", &target, .{ .level = .@"2" });
    try testing.expectEqualSlices(u8, &.{ 0xa1, 0x01 }, target[0..written]);
    written = try compress("", &target, .{ .level = .@"0" });
    try testing.expectEqualSlices(u8, &.{0x33}, target[0..written]);
    written = try compress("", &target, .{ .level = .@"1" });
    try testing.expectEqualSlices(u8, &.{0x33}, target[0..written]);
}

test "a one-byte input is stored uncompressed" {
    // `bytes <= 2` never compresses (q2/q3's `ShouldCompress`); the
    // fragment classes store it in an uncompressed meta-block too. q0/q1
    // force WBITS 18 with the empty last block.
    var target: [16]u8 = @splat(0);
    var written = try compress("A", &target, .{});
    try testing.expectEqualSlices(u8, &.{ 0x21, 0x00, 0x00, 0x04, 0x41, 0x03 }, target[0..written]);
    written = try compress("A", &target, .{ .level = .@"2" });
    try testing.expectEqualSlices(u8, &.{ 0x21, 0x00, 0x00, 0x04, 0x41, 0x03 }, target[0..written]);
    const fragment_bytes = [_]u8{ 0x03, 0x00, 0x80, 0x41, 0x03 };
    written = try compress("A", &target, .{ .level = .@"0" });
    try testing.expectEqualSlices(u8, &fragment_bytes, target[0..written]);
    written = try compress("A", &target, .{ .level = .@"1" });
    try testing.expectEqualSlices(u8, &fragment_bytes, target[0..written]);
}

test "q10/q11 pin the CLI's empty and one-byte bytes and the target cap" {
    // RFC 7932 §9.1, §9.2 — WBITS 10 plus the empty last meta-block, and the
    // uncompressed one-byte meta-block, at the optimal-parse qualities.
    var target: [16]u8 = @splat(0);
    for ([_]Level{ .@"10", .@"11" }) |level| {
        var written = try compress("", &target, .{
            .level = level,
            .allocator = testing.allocator,
        });
        try testing.expectEqualSlices(u8, &.{ 0xa1, 0x01 }, target[0..written]);
        written = try compress("A", &target, .{
            .level = level,
            .allocator = testing.allocator,
        });
        try testing.expectEqualSlices(
            u8,
            &.{ 0x21, 0x00, 0x00, 0x04, 0x41, 0x03 },
            target[0..written],
        );
        var tiny: [4]u8 = @splat(0xA5);
        try testing.expectError(
            error.BufferTooSmall,
            compress("hello world, hello world", &tiny, .{
                .level = level,
                .allocator = testing.allocator,
            }),
        );
        for (tiny) |byte| try testing.expectEqual(@as(u8, 0xA5), byte);
    }
}

test "the quality level enum and its numeric boundary" {
    try testing.expectEqual(@as(?Level, .@"0"), Level.fromInt(0));
    try testing.expectEqual(@as(?Level, .@"1"), Level.fromInt(1));
    try testing.expectEqual(@as(?Level, .@"2"), Level.fromInt(2));
    try testing.expectEqual(@as(?Level, .@"3"), Level.fromInt(3));
    try testing.expectEqual(@as(?Level, .@"4"), Level.fromInt(4));
    try testing.expectEqual(@as(?Level, .@"5"), Level.fromInt(5));
    try testing.expectEqual(@as(?Level, .@"6"), Level.fromInt(6));
    try testing.expectEqual(@as(?Level, .@"7"), Level.fromInt(7));
    try testing.expectEqual(@as(?Level, .@"8"), Level.fromInt(8));
    try testing.expectEqual(@as(?Level, .@"9"), Level.fromInt(9));
    try testing.expectEqual(@as(?Level, .@"10"), Level.fromInt(10));
    try testing.expectEqual(@as(?Level, .@"11"), Level.fromInt(11));
    try testing.expectEqual(@as(?Level, null), Level.fromInt(12));
    try testing.expectEqual(@as(?Level, null), Level.fromInt(255));
    const default_options: Options = .{};
    try testing.expectEqual(@as(Level, .@"3"), default_options.level);
    try testing.expectEqual(@as(?Allocator, null), default_options.allocator);
}

test "q4-q11 without an allocator is AllocatorRequired" {
    var target: [256]u8 = @splat(0);
    for ([_]Level{ .@"4", .@"5", .@"6", .@"7", .@"8", .@"9", .@"10", .@"11" }) |level| {
        try testing.expectError(
            error.AllocatorRequired,
            compress("hello world", &target, .{ .level = level }),
        );
    }
}

test "the one-shot matches the pinned CLI rows at every implemented level" {
    const rows = [_]struct { level: Level, stream: golden.Stream }{
        .{ .level = .@"0", .stream = golden.cli_golden_q0 },
        .{ .level = .@"1", .stream = golden.cli_golden_q1 },
        .{ .level = .@"2", .stream = golden.cli_golden_q2 },
        .{ .level = .@"3", .stream = golden.cli_golden_q3 },
        .{ .level = .@"4", .stream = golden.cli_golden_q4 },
        .{ .level = .@"5", .stream = golden.cli_golden_q5 },
        .{ .level = .@"6", .stream = golden.cli_golden_q6 },
        .{ .level = .@"7", .stream = golden.cli_golden_q7 },
        .{ .level = .@"8", .stream = golden.cli_golden_q8 },
        .{ .level = .@"9", .stream = golden.cli_golden_q9 },
        .{ .level = .@"10", .stream = golden.cli_golden_q10 },
        .{ .level = .@"11", .stream = golden.cli_golden_q11 },
    };
    for (rows) |row| {
        const cap = maxCompressedLength(row.stream.plain.len);
        const target = try testing.allocator.alloc(u8, cap + 1);
        defer testing.allocator.free(target);
        fastmem.set(u8, target, 0xA5);
        const written = try compress(row.stream.plain, target, .{
            .level = row.level,
            .allocator = testing.allocator,
        });
        try testing.expectEqualSlices(u8, row.stream.bytes, target[0..written]);
        try testing.expectEqual(@as(u8, 0xA5), target[written]);
        const plain = try testing.allocator.alloc(u8, row.stream.plain.len);
        defer testing.allocator.free(plain);
        const decoded = try decode.decompress(target[0..written], plain);
        try testing.expectEqualSlices(u8, row.stream.plain, plain[0..decoded]);
    }
}

test "the q2 fresh-tree row matches the CLI" {
    // More than 128 commands: q2 uses fresh fast trees instead of the
    // static command/distance trees.
    const row = golden.cli_golden_q2_records;
    const cap = maxCompressedLength(row.plain.len);
    const target = try testing.allocator.alloc(u8, cap);
    defer testing.allocator.free(target);
    const written = try compress(row.plain, target, .{ .level = .@"2" });
    try testing.expectEqualSlices(u8, row.bytes, target[0..written]);
    const plain = try testing.allocator.alloc(u8, row.plain.len);
    defer testing.allocator.free(plain);
    const decoded = try decode.decompress(target[0..written], plain);
    try testing.expectEqualSlices(u8, row.plain, plain[0..decoded]);
}

test "the 64-KiB splitter/context anchors match the CLI at q4, q5, q9, q10, and q11" {
    const rows = [_]struct { level: Level, stream: golden.Stream }{
        .{ .level = .@"4", .stream = golden.cli_golden_q4_anchor },
        .{ .level = .@"5", .stream = golden.cli_golden_q5_anchor },
        .{ .level = .@"9", .stream = golden.cli_golden_q9_anchor },
        .{ .level = .@"10", .stream = golden.cli_golden_q10_anchor },
        .{ .level = .@"11", .stream = golden.cli_golden_q11_anchor },
    };
    for (rows) |row| {
        const cap = maxCompressedLength(row.stream.plain.len);
        const target = try testing.allocator.alloc(u8, cap + 1);
        defer testing.allocator.free(target);
        fastmem.set(u8, target, 0xA5);
        const written = try compress(row.stream.plain, target, .{
            .level = row.level,
            .allocator = testing.allocator,
        });
        try testing.expectEqualSlices(u8, row.stream.bytes, target[0..written]);
        try testing.expectEqual(@as(u8, 0xA5), target[written]);
        const plain = try testing.allocator.alloc(u8, row.stream.plain.len + 1);
        defer testing.allocator.free(plain);
        fastmem.set(u8, plain, 0xA5);
        const decoded = try decode.decompress(target[0..written], plain[0..row.stream.plain.len]);
        try testing.expectEqualSlices(u8, row.stream.plain, plain[0..decoded]);
        try testing.expectEqual(@as(u8, 0xA5), plain[decoded]);
    }
}

test "the >=1-MiB size-hint rows match the CLI's SHA-256 pins at q4-q11" {
    const source = try testing.allocator.alloc(u8, golden.big_prose_len);
    defer testing.allocator.free(source);
    golden.fillBigProse(source);
    const cap = maxCompressedLength(source.len);
    const target = try testing.allocator.alloc(u8, cap + 1);
    defer testing.allocator.free(target);
    for (golden.big_prose_pins) |pin| {
        const level = Level.fromInt(pin.level).?;
        fastmem.set(u8, target, 0xA5);
        const written = try compress(source, target, .{
            .level = level,
            .allocator = testing.allocator,
        });
        try testing.expectEqual(pin.stream_len, written);
        try testing.expectEqual(@as(u8, 0xA5), target[written]);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(target[0..written], &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        try testing.expectEqualSlices(u8, pin.sha256_hex, &hex);
        const plain = try testing.allocator.alloc(u8, source.len + 1);
        defer testing.allocator.free(plain);
        fastmem.set(u8, plain, 0xA5);
        const decoded = try decode.decompress(target[0..written], plain[0..source.len]);
        try testing.expectEqual(source.len, decoded);
        try testing.expectEqualSlices(u8, source, plain[0..decoded]);
        try testing.expectEqual(@as(u8, 0xA5), plain[decoded]);
    }
}

test "q4-q11 working allocation failures return OutOfMemory and free everything" {
    const source = "hello world, hello world, hello world";
    var target: [512]u8 = undefined;
    // Enough indices to cross every allocation site in the setup and the
    // q10/q11 optimal-parse state; a failure is always OutOfMemory (or a
    // later success), never a leak.
    for ([_]Level{ .@"4", .@"10", .@"11" }) |level| {
        for (0..64) |fail_index| {
            var failing: testing.FailingAllocator = .init(
                testing.allocator,
                .{ .fail_index = fail_index },
            );
            const result = compress(source, &target, .{
                .level = level,
                .allocator = failing.allocator(),
            });
            if (result) |written| {
                try testing.expect(written > 0);
            } else |err| {
                try testing.expectEqual(error.OutOfMemory, err);
            }
            try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        }
    }
}
test "the window is sized to the input" {
    try testing.expectEqual(@as(u6, 10), windowBitsFor(0));
    try testing.expectEqual(@as(u6, 10), windowBitsFor(1008));
    try testing.expectEqual(@as(u6, 11), windowBitsFor(1009));
    try testing.expectEqual(@as(u6, 12), windowBitsFor(2048));
    try testing.expectEqual(@as(u6, 17), windowBitsFor(65536));
    try testing.expectEqual(@as(u6, 18), windowBitsFor(131072));
    try testing.expectEqual(@as(u6, 19), windowBitsFor(262144));
    try testing.expectEqual(@as(u6, 24), windowBitsFor(1 << 24));
}

test "round trip: shapes through the one-shot at every level" {
    const shapes = [_][]const u8{
        "",
        "A",
        "hello world",
        repeat.repeatString("the quick brown fox jumps over the lazy dog. ", 200),
        repeat.repeatString("\x5a", 3000),
        "abcabcabcabcabcabc",
    };
    for ([_]Level{
        .@"0", .@"1", .@"2", .@"3", .@"4",  .@"5",
        .@"6", .@"7", .@"8", .@"9", .@"10", .@"11",
    }) |level| {
        for (shapes) |shape| try roundTripLevel(level, shape);
    }
}

test "round trip: a multi-meta-block input" {
    // 300 KiB crosses the 16-KiB input-block cadence several times and the
    // window-by-size ladder.
    var source: [300 * 1024]u8 = undefined;
    for (&source, 0..) |*byte, i| byte.* = @truncate((i * 7) ^ (i >> 5));
    for ([_]Level{
        .@"0", .@"1", .@"2", .@"3", .@"4",  .@"5",
        .@"6", .@"7", .@"8", .@"9", .@"10", .@"11",
    }) |level| {
        try roundTripLevel(level, &source);
    }
}

test "round trip: incompressible data takes the uncompressed path" {
    var source: [64 * 1024]u8 = undefined;
    var rng: std.Random.DefaultPrng = .init(0x5eed);
    rng.random().bytes(&source);
    for ([_]Level{
        .@"0", .@"1", .@"2", .@"3", .@"4",  .@"5",
        .@"6", .@"7", .@"8", .@"9", .@"10", .@"11",
    }) |level| {
        try roundTripLevel(level, &source);
        try testing.expect(maxCompressedLength(source.len) >= source.len);
    }
}

test "maxCompressedLength bounds the stream" {
    // The empty input's two-byte stream and the one-byte input's six.
    try testing.expect(maxCompressedLength(0) >= 2);
    try testing.expect(maxCompressedLength(1) >= 6);
    // The bound is the reference's own worst case: the CLI emitted `N + 11`
    // on a 128-KiB adversarial input, past §11.1's trivial bound.
    try testing.expect(maxCompressedLength(1 << 17) >= (1 << 17) + 11);
}

test "a target smaller than the stream is BufferTooSmall, never a short write" {
    var target: [4]u8 = @splat(0xA5);
    try testing.expectError(error.BufferTooSmall, compress("hello world", &target, .{}));
    // Nothing past the cap was touched.
    for (target) |byte| try testing.expectEqual(@as(u8, 0xA5), byte);
    // The exact-size target fits.
    var exact: [16]u8 = @splat(0);
    const written = try compress("hello world", &exact, .{});
    try testing.expectEqual(@as(usize, 16), written);
}
