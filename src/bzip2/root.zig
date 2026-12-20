//! bzip2 encoder and decoder in pure Zig. The encoder layers are the
//! RLE1/BWT/MTF transforms (`encode_bwt.zig`), the Huffman tables and the
//! MSB-first bit writer (`encode_huffman.zig`), the one-shot `encode`, and
//! the streaming `Writer`; the decoder layers are the checksum kernel
//! (`crc32.zig`), the MSB-first bit reader (`bits.zig`), the format constants
//! (`common.zig`), the framing and Huffman layers, the block pipeline, the
//! one-shot `decode`, and the streaming `Reader`. Imports only `std` and
//! `fastmem`; no heap allocation on any path.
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
/// The streaming encoder: an `Io.Writer` over one bzip2 stream, the
/// caller-owned `Writer.Buffer` (the one-shot encoder's workspace), `finish`,
/// and `streamAll`.
pub const Writer = @import("Writer.zig");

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
    _ = Writer;
    _ = huffman;
    _ = @import("fuzz.zig");
    _ = @import("golden.zig");
    testing.refAllDecls(@This());
}
