//! xz (`.xz` container, LZMA2 filter, LZMA1 core): the encoder and decoder.
//! This is the `compress.xz` namespace; imports only `std` and `fastmem`, and
//! never allocates.
//!
//! Format: docs/specs/xz-file-format.txt and
//! docs/specs/lzma-specification.txt. API: README.md.

const std = @import("std");
const testing = std.testing;

/// One-shot decompression: `decompress` and its error set,
/// `DecompressError`.
pub const decode = @import("decode.zig");
/// One-shot compression: `compress`, `compressBuffered`,
/// `maxCompressedLength`, `Options`, `Level`, `Check`, and `Buffer`.
pub const encode = @import("encode.zig");
/// Streaming decompression: `Reader`, its `Buffer(dict_len)`, `streamOne`,
/// and `streamAll`.
pub const Reader = @import("Reader.zig");
/// Streaming compression: `Writer`, its `Buffer(dict_len)`, `init`,
/// `finish`, and `streamAll`.
pub const Writer = @import("Writer.zig");

test {
    _ = @import("check.zig");
    _ = @import("crc64.zig");
    _ = decode;
    _ = @import("encode.zig");
    _ = @import("frame.zig");
    _ = @import("fuzz.zig");
    _ = @import("golden.zig");
    _ = @import("lzma.zig");
    _ = @import("lzma_encode.zig");
    _ = @import("lzma2.zig");
    _ = @import("lzma2_encode.zig");
    _ = @import("match_encode.zig");
    _ = @import("range.zig");
    _ = @import("range_encode.zig");
    _ = @import("stream_encode.zig");
    _ = Writer;
    _ = Reader;
    testing.refAllDecls(@This());
}
