//! xz (`.xz` container, LZMA2 filter, LZMA1 core): the decoder. This is the
//! `compress.xz` namespace; imports only `std` and `fastmem`, and never
//! allocates. The encoder (`encode` and `Writer`) lands in a later change.
//!
//! Format: docs/specs/xz-file-format.txt and
//! docs/specs/lzma-specification.txt. API: README.md.

const std = @import("std");
const testing = std.testing;

/// One-shot decompression: `decompress` and its error set,
/// `DecompressError`.
pub const decode = @import("decode.zig");
/// Streaming decompression: `Reader`, its `Buffer(dict_len)`, `streamOne`,
/// and `streamAll`.
pub const Reader = @import("Reader.zig");

test {
    _ = @import("check.zig");
    _ = @import("crc64.zig");
    _ = decode;
    _ = @import("frame.zig");
    _ = @import("fuzz.zig");
    _ = @import("golden.zig");
    _ = @import("lzma.zig");
    _ = @import("lzma_encode.zig");
    _ = @import("lzma2.zig");
    _ = @import("match_encode.zig");
    _ = @import("range.zig");
    _ = @import("range_encode.zig");
    _ = Reader;
    testing.refAllDecls(@This());
}
