//! The encoder's bit-writing layer (RFC 7932 §1.5.1, §9.1, §9.2): the bit
//! writer over a slice, a counting sink, or the streaming output window,
//! the stream header's WBITS code, and the meta-block length code.
//!
//! Format: docs/specs/rfc7932-brotli.txt.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;

const math = @import("encode_math.zig");

/// The emission's failures: the one-shot's target running out of room (the
/// sizing pass proves it will not, before the first byte) and the streaming
/// sink's output failing.
pub const EmitError = error{ BufferTooSmall, WriteFailed };

/// Where a bit writer's whole bytes go.
pub const Sink = union(enum) {
    /// The one-shot's target. The sizing pass has already proved every
    /// meta-block fits, so the writes are asserted, never checked.
    slice: []u8,
    /// The streaming `Writer`: a bounded window flushed to `output`.
    stream: Stream,
    /// Counting only: the sizing pass, which must count exactly the bits
    /// the writing pass emits.
    count: void,

    /// The bytes left in a slice sink, if this is one: the streaming and
    /// counting sinks have no cap.
    pub fn room(self: *const Sink, written: usize) ?usize {
        return switch (self.*) {
            .slice => |target| target.len - written,
            else => null,
        };
    }

    pub const Stream = struct {
        output: *Io.Writer,
        buffer: []u8,
        len: usize,

        /// A windowed stream sink at the start of `buffer`.
        pub fn init(output: *Io.Writer, buffer: []u8) Stream {
            return .{ .output = output, .buffer = buffer, .len = 0 };
        }

        pub fn byte(self: *Stream, b: u8) EmitError!void {
            if (self.len == self.buffer.len) try self.flush();
            self.buffer[self.len] = b;
            self.len += 1;
        }

        /// Hand the buffered bytes to the output. `finish` calls this after
        /// the last meta-block, so nothing is left behind.
        pub fn flush(self: *Stream) EmitError!void {
            if (self.len == 0) return;
            try self.output.writeAll(self.buffer[0..self.len]);
            self.len = 0;
        }
    };
};

/// §1.5.1's bit writer: integers pack least significant bit first into bytes
/// in increasing order, and the whole bytes go to `sink`. The writer counts
/// the same bits in every mode, so the sizing pass and the writing pass
/// agree byte for byte.
pub const BitWriter = struct {
    sink: Sink,
    /// Bits appended so far, the pending partial byte included: the wire
    /// position.
    bit_pos: usize,
    /// Whole bytes handed to the sink.
    written: usize,
    /// The pending bits, LSB first.
    bits: u64,
    /// The pending bit count, below eight between writes.
    pending_len: u7,

    /// A writer at the start of its stream, with no pending bits.
    pub fn init(sink: Sink) BitWriter {
        return .{ .sink = sink, .bit_pos = 0, .written = 0, .bits = 0, .pending_len = 0 };
    }

    /// A counting writer: no bytes, the same bit arithmetic.
    pub fn counting() BitWriter {
        return .init(.{ .count = {} });
    }

    /// Append `n` bits of `value`, least significant first (§1.5.1).
    pub fn writeBits(self: *BitWriter, value: u64, n: u6) EmitError!void {
        assert(n <= 56);
        assert(n == 0 or (value >> @intCast(n)) == 0);
        self.bits |= value << @intCast(self.pending_len);
        self.pending_len += n;
        self.bit_pos += n;
        while (self.pending_len >= 8) {
            const byte: u8 = @truncate(self.bits);
            switch (self.sink) {
                .slice => |target| {
                    if (self.written >= target.len) return error.BufferTooSmall;
                    target[self.written] = byte;
                },
                .stream => |*stream| try stream.byte(byte),
                .count => {},
            }
            self.written += 1;
            self.bits >>= 8;
            self.pending_len -= 8;
        }
    }

    /// §9.2's zero fill: pad to the next byte boundary.
    pub fn byteAlign(self: *BitWriter) EmitError!void {
        if (self.pending_len != 0) try self.writeBits(0, @intCast(8 - self.pending_len));
    }

    /// The number of whole bytes on the wire.
    pub fn bytePos(self: *const BitWriter) usize {
        return self.written;
    }

    /// The writer's position, for a sizing pass that must rewind.
    pub const Mark = struct {
        bit_pos: usize,
        written: usize,
        bits: u64,
        pending_len: u7,
    };

    pub fn mark(self: *const BitWriter) Mark {
        return .{
            .bit_pos = self.bit_pos,
            .written = self.written,
            .bits = self.bits,
            .pending_len = self.pending_len,
        };
    }

    pub fn restore(self: *BitWriter, saved: Mark) void {
        self.bit_pos = saved.bit_pos;
        self.written = saved.written;
        self.bits = saved.bits;
        self.pending_len = saved.pending_len;
    }
};

/// §9.1's `EncodeWindowBits` in its two fields: the header's WBITS code, its
/// bit count, and its value. A writer appends it with `writeBits(value,
/// bits)`.
pub const WindowHeader = struct {
    value: u64,
    bits: u6,
};

/// §9.1's WBITS code for `lgwin` 10..24.
pub fn windowHeader(lgwin: u6) WindowHeader {
    if (lgwin == 16) return .{ .value = 0, .bits = 1 };
    if (lgwin == 17) return .{ .value = 1, .bits = 7 };
    if (lgwin > 17) return .{ .value = ((@as(u64, lgwin) - 17) << 1) | 0x01, .bits = 4 };
    return .{ .value = ((@as(u64, lgwin) - 8) << 4) | 0x01, .bits = 7 };
}

/// §9.1's stream header: the `lgwin` 1..7-bit code (`EncodeWindowBits`).
pub fn storeWindowBits(w: *BitWriter, lgwin: u6) EmitError!void {
    const header = windowHeader(lgwin);
    try w.writeBits(header.value, header.bits);
}

/// §9.2 — `BrotliEncodeMlen`: the MNIBBLES 2-bit code and MLEN-1 in nibbles,
/// least significant nibble first.
pub const Mlen = struct {
    nibbles: u64,
    bits: u64,
    nbits: u6,
};

pub fn encodeMlen(length: usize) Mlen {
    assert(length > 0);
    assert(length <= 1 << 24);
    const lg: u32 = if (length == 1) 1 else math.log2FloorNonZero(length - 1) + 1;
    const mnibbles: u32 = (if (lg < 16) 16 else lg + 3) / 4;
    assert(mnibbles >= 4);
    assert(mnibbles <= 6);
    return .{
        .nibbles = mnibbles - 4,
        .bits = length - 1,
        .nbits = @intCast(mnibbles * 4),
    };
}
