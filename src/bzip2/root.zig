//! bzip2 encoder and decoder in pure Zig. The decoder lands in layers: the checksum
//! kernel (`crc32.zig`), the MSB-first bit reader (`bits.zig`), the format
//! constants (`common.zig`), then the framing and Huffman layers, the block
//! pipeline, the one-shot `decode`, and the streaming `Reader`. Imports only
//! `std` and `fastmem`; no heap allocation on any decode path.
//!
//! bzip2 has no published specification; the contract is libbzip2 1.0.8's
//! source (see `docs/specs/README.md`). API: README.md.

const std = @import("std");
const testing = std.testing;

const bits = @import("bits.zig");
const block = @import("block.zig");
const buffer = @import("buffer.zig");
const bwt = @import("bwt.zig");
const common = @import("common.zig");
const crc32 = @import("crc32.zig");
const encode_bwt = @import("encode_bwt.zig");
const encode_huffman = @import("encode_huffman.zig");
const frame = @import("frame.zig");
const huffman = @import("huffman.zig");

/// The one-shot decoder: `decompress`, `decompressBuffered`,
/// `decompressCounted`, `DecompressError`, `Buffer`, and the pinned
/// `max_block_size` and `max_block_expansion` limits.
pub const decode = @import("decode.zig");
/// The one-shot encoder: `compress`, `compressBuffered`, `Level`,
/// `Options`, `Error`, `Buffer`, and the pinned `maxCompressedLength`.
pub const encode = @import("encode.zig");
/// The streaming decoder: an `Io.Reader` over one bzip2 stream, the
/// caller-owned `Reader.Buffer` (the one-shot decoder's workspace), and the
/// `streamAll` multi-stream walk.
pub const Reader = @import("Reader.zig");

test {
    _ = bits;
    _ = block;
    _ = buffer;
    _ = bwt;
    _ = common;
    _ = crc32;
    _ = decode;
    _ = encode;
    _ = encode_bwt;
    _ = encode_huffman;
    _ = frame;
    _ = Reader;
    _ = huffman;
    _ = @import("fuzz.zig");
    _ = @import("golden.zig");
    testing.refAllDecls(@This());
}
