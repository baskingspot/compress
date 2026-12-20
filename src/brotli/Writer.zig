//! brotli.Writer: a compressing `Io.Writer` that produces one brotli stream
//! (RFC 7932) at any implemented quality `q0`-`q9` — the same algorithms as
//! `encode.compress`, driven from a streaming input. `q0`-`q3` use the
//! caller's `Buffer` and allocate nothing; `q4`-`q9` allocate their setup
//! state from `Options.allocator` at `init` and free it in `finish` or
//! `deinit`. `finish` is required: the stream is incomplete without it.
//!
//! The input accumulates in a 16-KiB staging block and is copied into the
//! history ring in the reference encoder's input-block cadence, so a `Writer`
//! fed everything at once emits the same stream as the one-shot at the same
//! window. A mid-stream `flush` forces the pending meta-block out, which is
//! the reference's `BROTLI_OPERATION_FLUSH`; the streams it produces are
//! valid streams, not byte-pinned ones (the one-shot is the byte-parity
//! artifact).
//!
//! Format: docs/specs/rfc7932-brotli.txt. API: README.md.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const testing = std.testing;

const fastmem = @import("fastmem");

const repeat = @import("../repeat.zig");
const decode = @import("decode.zig");
const encode = @import("encode.zig");
/// The input staging size: the reference's `lgblock` is 14 below the
/// block-split qualities, so the matcher sees 16-KiB input blocks.
const chunk_len = encode.input_block_size;
const match = encode.match;
const encode_bits = @import("encode_bits.zig");
const fragment = @import("encode_fragment.zig");
const fragment_common = @import("encode_fragment_common.zig");
const fragment_two_pass = @import("encode_fragment_two_pass.zig");
const encode_high = @import("encode_high.zig");

/// The output window the emission flushes through: compressed bytes reach
/// `output` in blocks of at most this size.
const out_len = 1 << 16;

/// The q0/q1 streaming chunk: one staging block. A fragment call's output
/// is bounded by the reference's `2*chunk + 503` bytes, which fits in
/// `Buffer.out`.
const fragment_command_capacity = 3 * chunk_len / 5 + 4;

/// The ring's proper size, the reference's `ComputeRbBits`: at least
/// `lgwin + 1` bits, so a whole input block fits and the copy tail is
/// smaller than the ring.
fn ringSize(comptime window_wbits: usize) usize {
    const lgwin: usize = @max(window_wbits, 14);
    const bits: u6 = @intCast(1 + lgwin);
    return @as(usize, 1) << @intCast(bits);
}

/// The caller-provided buffer for `Buffer(window_wbits)`: the history ring
/// with its 16-KiB mirror, the q3 bucket table, the delayed commands, the
/// tree-build scratch, the input staging block, and the compressed-output
/// window.
pub fn Buffer(comptime window_wbits: usize) type {
    comptime {
        if (@sizeOf(fragment_common.FragmentArena) > @sizeOf(encode.Scratch)) {
            @compileError("the fragment arena does not fit in encode.Scratch");
        }
        if (@alignOf(fragment_common.FragmentArena) > @alignOf(encode.Scratch)) {
            @compileError("the fragment arena needs more alignment than encode.Scratch");
        }
        if (fragment_command_capacity * @sizeOf(u32) + chunk_len >
            @sizeOf([encode.max_commands]match.Command))
        {
            @compileError("the q1 fragment buffers do not fit in Buffer.commands");
        }
        if (2 * chunk_len + 503 > out_len) {
            @compileError("a fragment chunk's storage can exceed Buffer.out");
        }
    }
    return struct {
        /// The ring plus a mirror of the ring's first 16 KiB: a read of up
        /// to one input block can run past the ring's end, and the
        /// reference's ring keeps those bytes copied there.
        ring: [ringSize(window_wbits) + chunk_len]u8,
        /// The q3 bucket table: the reference's `H3` is always
        /// `1 << 16` entries.
        hash: [encode.bucket_entries]u32,
        /// The delayed commands of the pending meta-block.
        commands: [encode.max_commands]match.Command,
        /// The tree-build scratch.
        scratch: encode.Scratch,
        /// The input staging block: the `Io.Writer`'s own buffer region.
        staging: [chunk_len]u8,
        /// The compressed-output window.
        out: [out_len]u8,
    };
}

/// The reference encoder library's default window: 22, 4,194,288 bytes.
pub const default_window_wbits: usize = 22;

/// `Buffer(22)`: about 8.7 MiB. Keep it in static or heap storage.
pub const DefaultBuffer = Buffer(default_window_wbits);

const Writer = @This();

/// The `Io.Writer` interface: write the uncompressed bytes through
/// `&w.writer`.
writer: Io.Writer,
/// The sink the compressed stream is written to.
output: *Io.Writer,
/// The caller's buffer regions.
ring: []u8,
mask: usize,
staging: []u8,
/// The encoder core: the matcher over `ring`, the delayed commands, the
/// distance ring, and the bit writer over the output window.
state: encode.State,
/// The stream's window bits.
lgwin: u6,
/// The stream's compression class.
level: encode.Level,
/// The q0/q1 fragment regions, overlaid on the buffer (see `Buffer`).
fragment_arena: *fragment_common.FragmentArena,
fragment_commands: []u32,
fragment_literals: []u8,
fragment_hash: []u32,
fragment_out: []u8,
/// The q0/q1 pending partial byte and its bit count between chunks.
fragment_pending: u8,
fragment_bits: u3,
/// Whether the stream header is on the wire. It is written with the first
/// meta-block, so `init` cannot fail.
started: bool,
/// The q4-q9 heap setup state; null at q0-q3.
high: ?*encode_high.HighState,

const vtable: Io.Writer.VTable = .{
    .drain = drain,
    .flush = flush,
    .rebase = rebase,
};

/// Start a brotli stream into `output`, accumulating input in `buffer` and
/// searching a `window_wbits` window. Write through `&w.writer`, then call
/// `finish`. `q4`-`q9` require `options.allocator` and allocate their setup
/// state here; `finish` or `deinit` frees it.
///
/// Stack: `Buffer(window_wbits)` is MiB-scale and lives in the caller's
/// storage; the writer itself is KiB-scale.
pub fn init(
    comptime window_wbits: usize,
    output: *Io.Writer,
    buffer: *Buffer(window_wbits),
    options: encode.Options,
) error{ AllocatorRequired, OutOfMemory }!Writer {
    assert(window_wbits >= 10);
    assert(window_wbits <= 24);
    const ring_size = ringSize(window_wbits);
    const level_number: u8 = @backingInt(options.level);
    var high: ?*encode_high.HighState = null;
    if (level_number >= 4) {
        const allocator = options.allocator orelse return error.AllocatorRequired;
        const quality: u4 = @intCast(level_number);
        const ptr = allocator.create(encode_high.HighState) catch return error.OutOfMemory;
        ptr.* = encode_high.HighState.init(
            allocator,
            quality,
            @intCast(window_wbits),
            0,
            encode.BitWriter.init(.{ .stream = .init(output, &buffer.out) }),
            .{ .ring = {} },
        ) catch |err| {
            allocator.destroy(ptr);
            return err;
        };
        high = ptr;
    }
    const mode: match.Mode = switch (options.level) {
        .@"0", .@"1" => .q3,
        .@"2" => .q2,
        .@"3", .@"4", .@"5", .@"6", .@"7", .@"8", .@"9", .@"10", .@"11" => .q3,
    };
    const arena: *fragment_common.FragmentArena = @ptrCast(@alignCast(&buffer.scratch));
    const command_bytes: [*]u8 = @ptrCast(&buffer.commands);
    const fragment_commands =
        @as([*]u32, @ptrCast(@alignCast(command_bytes)))[0..fragment_command_capacity];
    const fragment_literals =
        command_bytes[fragment_command_capacity * @sizeOf(u32) ..][0..chunk_len];
    var pending: u8 = 0;
    var pending_bits: u3 = 0;
    if (options.level == .@"0" or options.level == .@"1") {
        const header = encode_bits.windowHeader(fragment.headerWindowBits(@intCast(window_wbits)));
        pending = @truncate(header.value);
        pending_bits = @intCast(header.bits);
        if (options.level == .@"0") fragment.initCommandPrefixCodes(arena);
    }
    var state: encode.State = .init(
        .init(
            .{ .buckets = &buffer.hash, .mode = mode, .dict_counters = .zero },
            .{ .bytes = &buffer.ring, .mask = ring_size - 1 },
            @intCast(window_wbits),
        ),
        .init(&buffer.commands),
        .init(.{ .stream = .init(output, &buffer.out) }),
        &buffer.scratch,
        encode.maxMetablockSize(@intCast(window_wbits)),
    );
    if (options.level == .@"2" or options.level == .@"3") state.matcher.hasher.init();
    return .{
        .writer = .{
            .buffer = &buffer.staging,
            .end = 0,
            .vtable = &vtable,
        },
        .output = output,
        .ring = &buffer.ring,
        .mask = ring_size - 1,
        .staging = &buffer.staging,
        .state = state,
        .lgwin = @intCast(window_wbits),
        .level = options.level,
        .fragment_arena = arena,
        .fragment_commands = fragment_commands,
        .fragment_literals = fragment_literals,
        .fragment_hash = &buffer.hash,
        .fragment_out = &buffer.out,
        .fragment_pending = pending,
        .fragment_bits = pending_bits,
        .started = false,
        .high = high,
    };
}

/// Free the q4-q9 setup state, if any. Safe after `finish` and for q0-q3.
// ziglint-ignore: Z030 -- deinit is idempotent: a no-op after finish and for q0-q3
pub fn deinit(self: *Writer) void {
    if (self.high) |high| {
        const allocator = high.allocator;
        high.deinit();
        allocator.destroy(high);
        self.high = null;
        self.writer = .failing;
    }
}

/// Complete the stream: process the buffered input, write the last
/// meta-block, flush the output window, and flush `output`. The stream is
/// complete only after this call, and the writer is unusable afterwards.
///
/// Returns `error.WriteFailed` if `output` fails; a writer that already
/// failed or already finished returns `error.WriteFailed` too, so a
/// truncated stream is never reported as complete.
pub fn finish(self: *Writer) Io.Writer.Error!void {
    if (self.writer.vtable != &vtable) return error.WriteFailed;
    defer self.writer = .failing;
    defer self.deinit();
    try self.process(self.writer.end, true, false);
    self.writer.end = 0;
    if (self.high) |high| {
        high.writer.sink.stream.flush() catch |err| return emitError(err);
    } else {
        self.state.writer.sink.stream.flush() catch |err| return emitError(err);
    }
    try self.output.flush();
}

/// The input the writer will accept before it must emit: the space left in
/// the staging block.
fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
    errdefer w.* = .failing;
    const self: *Writer = @alignCast(@fieldParentPtr("writer", w));
    var consumed: usize = 0;
    for (data[0 .. data.len - 1]) |bytes| {
        consumed += accept(w, bytes);
        if (w.end == w.buffer.len) break;
    }
    const pattern = data[data.len - 1];
    if (pattern.len != 0) {
        for (0..splat) |_| {
            if (w.end == w.buffer.len) break;
            consumed += accept(w, pattern);
        }
    }
    // A full staging block is one input block; a call that accepted nothing
    // still makes progress by processing what is buffered.
    if (w.end == w.buffer.len or consumed == 0) {
        try self.process(w.end, false, false);
        w.end = 0;
    }
    return consumed;
}

/// Force the pending meta-block out (the reference's `BROTLI_OPERATION_FLUSH`),
/// then flush `output`. The writer stays usable.
fn flush(w: *Io.Writer) Io.Writer.Error!void {
    errdefer w.* = .failing;
    const self: *Writer = @alignCast(@fieldParentPtr("writer", w));
    try self.process(w.end, false, true);
    w.end = 0;
    try self.output.flush();
}

/// Make room for `capacity` more bytes: process everything but the last
/// `preserve` buffered bytes, then leave that tail at the front.
fn rebase(w: *Io.Writer, preserve: usize, capacity: usize) Io.Writer.Error!void {
    errdefer w.* = .failing;
    assert(preserve + capacity <= w.buffer.len);
    const self: *Writer = @alignCast(@fieldParentPtr("writer", w));
    const keep = @min(preserve, w.end);
    try self.process(w.end - keep, false, false);
    fastmem.move(u8, w.buffer[0..keep], w.buffer[w.end - keep ..][0..keep]);
    w.end = keep;
}

/// Process the first `len` staging bytes: copy them into the ring and run
/// the encoder's input-block step. `force_flush` emits a meta-block in
/// this step; `is_last` ends the stream.
fn process(self: *Writer, len: usize, is_last: bool, force_flush: bool) Io.Writer.Error!void {
    assert(len <= self.staging.len);
    switch (self.level) {
        .@"0", .@"1" => {
            if (len == 0 and !is_last) return;
            return self.processFragment(self.staging[0..len], is_last);
        },
        .@"2", .@"3" => {},
        .@"4", .@"5", .@"6", .@"7", .@"8", .@"9", .@"10", .@"11" => {
            const high = self.high.?;
            if (!self.started) {
                encode.storeWindowBits(&high.writer, self.lgwin) catch |err| return emitError(err);
                self.started = true;
            }
            if (len != 0) high.copyChunk(self.staging[0..len]);
            high.feed(len, is_last, force_flush) catch |err| return highError(err);
            high.writer.sink.stream.flush() catch |err| return emitError(err);
            return;
        },
    }
    if (!self.started) {
        // The stream header rides with the first meta-block, so `init` has
        // nothing to fail on.
        encode.storeWindowBits(&self.state.writer, self.lgwin) catch |err| return emitError(err);
        self.started = true;
    }
    self.copyIntoRing(self.staging[0..len]);
    self.state.feed(len, is_last, force_flush) catch |err| return emitError(err);
    // Hand the meta-block's whole bytes to the output: a caller that flushes
    // mid-stream must see them, and `finish`'s own flush then has nothing
    // left to do.
    self.state.writer.sink.stream.flush() catch |err| return emitError(err);
}

/// Process one q0/q1 chunk through the fragment compressor into the output
/// window: partial bits are carried in `fragment_pending`/`fragment_bits`,
/// complete bytes are handed to `output`.
fn processFragment(
    self: *Writer,
    chunk: []const u8,
    is_last: bool,
) Io.Writer.Error!void {
    self.fragment_out[0] = self.fragment_pending;
    var storage: fragment_common.Storage = .over(self.fragment_out);
    storage.pos = self.fragment_bits;
    const quality: u8 = if (self.level == .@"0") 0 else 1;
    const table_size = fragment_common.hashTableSize(quality, chunk.len);
    fragment_common.zeroTable(self.fragment_hash, table_size);
    const outcome = if (self.level == .@"0")
        fragment.compressFragmentFast(
            self.fragment_arena,
            chunk,
            is_last,
            self.fragment_hash[0..table_size],
            &storage,
        )
    else
        fragment_two_pass.compressFragmentTwoPass(
            self.fragment_arena,
            chunk,
            is_last,
            self.fragment_commands,
            self.fragment_literals,
            self.fragment_hash[0..table_size],
            &storage,
        );
    outcome catch |err| return emitError(err);
    assert(storage.pos <= self.fragment_out.len * 8);
    const out_bytes = storage.pos >> 3;
    try self.output.writeAll(self.fragment_out[0..out_bytes]);
    const remaining_bits: u3 = @intCast(storage.pos & 7);
    if (remaining_bits != 0) {
        self.fragment_pending = self.fragment_out[out_bytes];
        self.fragment_bits = remaining_bits;
    } else {
        self.fragment_pending = 0;
        self.fragment_bits = 0;
    }
}

/// Copy one input block into the ring, splitting at the ring's end, and
/// refresh the mirror.
fn copyIntoRing(self: *Writer, chunk: []const u8) void {
    const index = self.state.input_pos & self.mask;
    const first = @min(chunk.len, self.ring.len - chunk_len - index);
    fastmem.copy(u8, self.ring[index..][0..first], chunk[0..first]);
    if (first < chunk.len) {
        fastmem.copy(u8, self.ring[0..][0 .. chunk.len - first], chunk[first..]);
    }
    const mirror_at = self.ring.len - chunk_len;
    fastmem.copy(u8, self.ring[mirror_at..][0..chunk_len], self.ring[0..chunk_len]);
}

/// Narrow the emission's error set to the writer's: the stream sink has no
/// cap, so `BufferTooSmall` cannot be raised here.
fn emitError(err: encode.EmitError) Io.Writer.Error {
    return switch (err) {
        error.WriteFailed => error.WriteFailed,
        error.BufferTooSmall => unreachable,
    };
}

/// The high-quality driver's errors at the `Io.Writer` surface: the stream
/// sink cannot cap, and an allocation failure has no name in the writer's
/// error set, so it fails the writer the same way an output error does.
fn highError(err: encode_high.HighError) Io.Writer.Error {
    return switch (err) {
        error.WriteFailed => error.WriteFailed,
        error.BufferTooSmall => unreachable,
        error.OutOfMemory => error.WriteFailed,
    };
}

/// Copy at most the staging block's remaining space from the front of
/// `bytes`, returning the bytes taken.
fn accept(w: *Io.Writer, bytes: []const u8) usize {
    const n = @min(bytes.len, w.buffer.len - w.end);
    fastmem.copy(u8, w.buffer[w.end..][0..n], bytes[0..n]);
    w.end += n;
    return n;
}

/// One-call pump: encode every byte of `in` into one stream on `out`, using
/// `buffer`. Returns the bytes read. `error.ReadFailed` is an input failure;
/// `error.WriteFailed` an output failure.
pub fn streamAll(
    comptime window_wbits: usize,
    in: *Io.Reader,
    out: *Io.Writer,
    buffer: *Buffer(window_wbits),
    options: encode.Options,
) error{ ReadFailed, WriteFailed, AllocatorRequired, OutOfMemory }!usize {
    var w: Writer = try .init(window_wbits, out, buffer, options);
    defer w.deinit();
    const n = try in.streamRemaining(&w.writer);
    try w.finish();
    return n;
}

// ---------------------------------------------------------------------------
// Tests. Every decode goes through the one-shot decoder, with the sentinel
// overrun rule: the target is pre-filled and the bytes past the decoded
// length must be untouched.
// ---------------------------------------------------------------------------

/// Encode `source` through a `Writer` at `window_wbits` and `level`, then
/// decode with the one-shot decoder and expect identity with the sentinel
/// rule enforced.
fn roundTripLevel(
    comptime window_wbits: usize,
    source: []const u8,
    level: encode.Level,
) !void {
    const gpa = testing.allocator;
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const buffer = try gpa.create(Buffer(window_wbits));
    defer gpa.destroy(buffer);
    var in: Io.Reader = .fixed(source);
    _ = try streamAll(window_wbits, &in, &out.writer, buffer, .{
        .level = level,
        .allocator = gpa,
    });

    const plain = try gpa.alloc(u8, source.len + 1);
    defer gpa.free(plain);
    fastmem.set(u8, plain, 0xA5);
    const decoded = try decode.decompress(out.written(), plain[0..source.len]);
    try testing.expectEqual(source.len, decoded);
    try testing.expectEqualSlices(u8, source, plain[0..decoded]);
    try testing.expectEqual(@as(u8, 0xA5), plain[decoded]);
}

fn roundTrip(comptime window_wbits: usize, source: []const u8) !void {
    try roundTripLevel(window_wbits, source, .@"3");
}

test "round trip: the README's shapes through a Writer" {
    try roundTrip(22, "");
    try roundTrip(22, "A");
    try roundTrip(22, "hello world");
    try roundTrip(22, repeat.repeatString("the quick brown fox jumps over the lazy dog. ", 200));
    try roundTrip(10, repeat.repeatString("\x5a", 3000));
    try roundTrip(24, "abcabcabcabcabcabc");
}

test "round trip: every implemented level through a Writer" {
    const text = repeat.repeatString("the quick brown fox jumps over the lazy dog. ", 200);
    const levels = [_]encode.Level{
        .@"0",  .@"1",  .@"2", .@"3", .@"4",
        .@"5",  .@"6",  .@"7", .@"8", .@"9",
        .@"10", .@"11",
    };
    for (levels) |level| {
        try roundTripLevel(22, "", level);
        try roundTripLevel(22, "A", level);
        try roundTripLevel(10, text, level);
        try roundTripLevel(22, text, level);
        try roundTripLevel(24, repeat.repeatString("\x5a", 3000), level);
    }
}

test "q4-q11 Writer.init allocation failures return OutOfMemory and free everything" {
    const gpa = testing.allocator;
    const buffer = try gpa.create(Buffer(16));
    defer gpa.destroy(buffer);
    var sink: Io.Writer.Allocating = .init(gpa);
    defer sink.deinit();
    for ([_]encode.Level{ .@"5", .@"10", .@"11" }) |level| {
        for (0..48) |fail_index| {
            var failing: testing.FailingAllocator = .init(
                gpa,
                .{ .fail_index = fail_index },
            );
            const result = Writer.init(16, &sink.writer, buffer, .{
                .level = level,
                .allocator = failing.allocator(),
            });
            if (result) |w| {
                var writer = w;
                writer.deinit();
            } else |err| {
                try testing.expectEqual(error.OutOfMemory, err);
            }
            try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        }
    }
    // A working-buffer allocation failure during a q11 write surfaces as
    // WriteFailed (the Io.Writer error set has no OOM) and leaves no leak.
    for (0..80) |fail_index| {
        var failing: testing.FailingAllocator = .init(
            gpa,
            .{ .fail_index = fail_index },
        );
        var w: Writer = Writer.init(16, &sink.writer, buffer, .{
            .level = .@"11",
            .allocator = failing.allocator(),
        }) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            continue;
        };
        const text = repeat.repeatString("the quick brown fox jumps over the lazy dog. ", 200);
        const outcome = w.writer.writeAll(text);
        if (outcome) |_| {
            w.finish() catch |err| {
                try testing.expectEqual(error.WriteFailed, err);
            };
        } else |err| {
            try testing.expectEqual(error.WriteFailed, err);
        }
        w.deinit();
        try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}
test "q4-q9 Writer.init needs an allocator and deinit frees an abandoned writer" {
    const gpa = testing.allocator;
    const buffer = try gpa.create(Buffer(16));
    defer gpa.destroy(buffer);
    var sink: Io.Writer.Allocating = .init(gpa);
    defer sink.deinit();
    for ([_]encode.Level{ .@"4", .@"5", .@"6", .@"7", .@"8", .@"9", .@"10", .@"11" }) |level| {
        try testing.expectError(
            error.AllocatorRequired,
            Writer.init(16, &sink.writer, buffer, .{ .level = level }),
        );
        var w: Writer = try .init(16, &sink.writer, buffer, .{
            .level = level,
            .allocator = gpa,
        });
        try w.writer.writeAll("abandoned before finish");
        w.deinit();
        // Safe to call again after deinit.
        w.deinit();
    }
}

test "round trip: fragment writers across multi-block input" {
    var source: [80 * 1024]u8 = undefined;
    for (&source, 0..) |*byte, i| byte.* = @truncate((i * 13) ^ (i >> 4));
    for ([_]encode.Level{ .@"0", .@"1" }) |level| {
        try roundTripLevel(17, &source, level);
    }
}

test "round trip: a multi-block input through a Writer" {
    var source: [100 * 1024]u8 = undefined;
    for (&source, 0..) |*byte, i| byte.* = @truncate((i * 7) ^ (i >> 5));
    try roundTrip(17, &source);
}

test "round trip: incompressible data through a Writer" {
    var source: [64 * 1024]u8 = undefined;
    var rng: std.Random.DefaultPrng = .init(0x5eed);
    rng.random().bytes(&source);
    try roundTrip(22, &source);
}

test "a Writer fed everything at once is the one-shot" {
    // The same algorithm over the same window: the streaming form's staging
    // cadence is the one-shot's input-block cadence.
    const gpa = testing.allocator;
    var source: [300 * 1024]u8 = undefined;
    for (&source, 0..) |*byte, i| byte.* = @truncate((i * 31) ^ (i >> 3));
    // 300 KiB needs lgwin 19 (the one-shot's automatic window).
    const lgwin = encode.windowBitsFor(source.len);
    try testing.expectEqual(@as(u6, 19), lgwin);
    const comptime_lgwin = 19;

    var streamed: Io.Writer.Allocating = .init(gpa);
    defer streamed.deinit();
    const buffer = try gpa.create(Buffer(comptime_lgwin));
    defer gpa.destroy(buffer);
    var in: Io.Reader = .fixed(&source);
    _ = try streamAll(comptime_lgwin, &in, &streamed.writer, buffer, .{});

    const one_shot = try gpa.alloc(u8, encode.maxCompressedLength(source.len));
    defer gpa.free(one_shot);
    const written = try encode.compress(&source, one_shot, .{});
    try testing.expectEqualSlices(u8, one_shot[0..written], streamed.written());
}

test "flush forces the pending meta-block out" {
    const gpa = testing.allocator;
    const buffer = try gpa.create(DefaultBuffer);
    defer gpa.destroy(buffer);
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var w: Writer = try .init(22, &out.writer, buffer, .{});
    defer w.deinit();
    try w.writer.writeAll("hello world, hello world, hello world");
    const before = out.written().len;
    try w.writer.flush();
    try testing.expect(out.written().len > before);
    // The stream so far is a valid non-last meta-block; finish completes it.
    try w.writer.writeAll(" and more");
    try w.finish();
    const plain = try gpa.alloc(u8, 128);
    defer gpa.free(plain);
    fastmem.set(u8, plain, 0xA5);
    const decoded = try decode.decompress(out.written(), plain);
    const want = "hello world, hello world, hello world and more";
    try testing.expectEqualStrings(want, plain[0..decoded]);
}

test "the buffer's size is the documented figure" {
    // README.md's writer figures are pinned here: Buffer(22) is about
    // 8.7 MiB, and the ring is the reference's `1 << (lgwin + 1)` plus the
    // 16-KiB mirror.
    try testing.expectEqual(@as(usize, (1 << 23) + (1 << 14)), ringSize(22) + chunk_len);
    try testing.expectEqual(@as(usize, (1 << 15) + (1 << 14)), ringSize(10) + chunk_len);
    try testing.expect(@sizeOf(DefaultBuffer) > 8 * 1024 * 1024);
    try testing.expect(@sizeOf(DefaultBuffer) < 9 * 1024 * 1024);
}

test "every window the format allows round-trips" {
    inline for (10..25) |w| {
        try roundTrip(w, repeat.repeatString("the quick brown fox jumps over the lazy dog. ", 40));
    }
}
