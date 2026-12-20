//! LZ4 blocks and frames: the raw block codec (`encode.compressBlock`,
//! `decode.decompressBlock`), one-shot frames (`encode.compress`,
//! `decode.decompress`), compression levels 1-12, and the streaming `Writer`
//! and `Reader`. Depends on `std`, `fastmem`, and the shared `src/internal/`
//! helpers; allocates nothing.
//!
//! The raw block has no decoded-length field; `decompressBlock` takes the
//! exact length as `target.len`, while the frame decoder takes a capacity and
//! checks every XXH32 checksum and the content size. No legacy frame or
//! dictionary API.
//!
//! Formats: docs/specs/lz4-block-format.md and docs/specs/lz4-frame-format.md.
//! Usage and sizing: `README.md`.

const std = @import("std");
const testing = std.testing;

pub const decode = @import("decode.zig");
pub const encode = @import("encode.zig");
pub const Reader = @import("Reader.zig");
pub const Writer = @import("Writer.zig");

test {
    _ = encode;
    _ = decode;
    _ = @import("Reader.zig");
    _ = @import("Writer.zig");
    _ = @import("xxh32.zig");
    _ = @import("frame.zig");
    _ = @import("golden.zig");
    _ = @import("fuzz.zig");
    testing.refAllDecls(@This());
}
