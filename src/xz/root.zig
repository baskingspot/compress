//! xz (`.xz` container, LZMA2 filter, LZMA1 core): the decoder. This is the
//! `compress.xz` namespace; imports only `std` and `fastmem`, and never
//! allocates.
//!
//! Format: docs/specs/xz-file-format.txt and
//! docs/specs/lzma-specification.txt. API: README.md.

const std = @import("std");
const testing = std.testing;

test {
    _ = @import("check.zig");
    _ = @import("crc64.zig");
    _ = @import("decode.zig");
    _ = @import("frame.zig");
    _ = @import("lzma.zig");
    _ = @import("lzma2.zig");
    _ = @import("range.zig");
    testing.refAllDecls(@This());
}
