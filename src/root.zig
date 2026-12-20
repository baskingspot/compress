//! Compression codecs in pure Zig: Snappy, LZ4, DEFLATE, gzip, zlib,
//! Zstandard, Brotli, bzip2, and xz.
//!
//! One module; each codec is a namespace under it. Codecs import only `std`
//! and `fastmem`, plus the shared `src/internal/` by relative import (gzip and
//! zlib also import `flate`), so a codec directory can be copied out together
//! with `src/internal/`.

const std = @import("std");
const testing = std.testing;

/// brotli (RFC 7932): one-shot `encode.compress` (qualities 0-3) and
/// `decode.decompress`, and the streaming `Reader` and `Writer`.
/// Caller-owned buffers, no heap allocation. API: `src/brotli/README.md`.
/// Format: docs/specs/rfc7932-brotli.txt.
pub const brotli = @import("brotli/root.zig");
/// bzip2: one-shot `encode.compress` (levels 1-9, byte-identical to
/// libbzip2 1.0.8's `bzip2 -<level> -c` and Python `bz2.compress`) and
/// `decode.decompress`, and the streaming `Reader` and `Writer` over
/// caller-owned buffers, no heap allocation. The decoder reads levels 1-9,
/// including randomized blocks. API: `src/bzip2/README.md`. Format: no
/// vendored spec; libbzip2 1.0.8 is the contract (`docs/specs/README.md`).
pub const bzip2 = @import("bzip2/root.zig");
/// Raw DEFLATE (RFC 1951): one-shot `encode.compress` and `decode.decompress`,
/// and the streaming `Reader` and `Writer`. Caller-owned buffers, no heap
/// allocation. API: `src/flate/README.md`. Format:
/// docs/specs/rfc1951-deflate.txt.
pub const flate = @import("flate/root.zig");
/// gzip (RFC 1952) over `flate`: one-shot `encode.compress` and
/// `decode.decompress`, and the streaming `Reader` and `Writer`. Caller-owned
/// buffers, no heap allocation. API: `src/gzip/README.md`. Format:
/// docs/specs/rfc1952-gzip.txt.
pub const gzip = @import("gzip/root.zig");
/// LZ4: raw blocks (`encode.compressBlock`, `decode.decompressBlock`), the
/// frame format with XXH32 checksums, linked blocks and skippable frames,
/// compression levels 1-12 (levels 2-12 byte-identical to liblz4 v1.10.0 on
/// independent blocks), and streaming `Reader`/`Writer`. Caller-owned buffers,
/// no heap allocation. API: `src/lz4/README.md`. Formats:
/// docs/specs/lz4-block-format.md and docs/specs/lz4-frame-format.md.
pub const lz4 = @import("lz4/root.zig");
/// Snappy blocks: `encode.compressBlock` and `decode.decompressBlock` over
/// caller-owned buffers, and a streaming `Reader` and `Writer` over a
/// length-prefixed framing of this package's own. No heap allocation. API:
/// `src/snappy/README.md`. Format:
/// docs/specs/snappy-format-description.txt.
pub const snappy = @import("snappy/root.zig");
/// xz (`.xz` container) over its private LZMA2 and LZMA1 core: the one-shot
/// `encode.compress` (levels 0-3) and `decode.decompress`, and the streaming
/// `Writer` and `Reader` with their `Buffer(dict_len)` types. Caller-owned
/// buffers, no heap allocation. API: `src/xz/README.md`. Formats:
/// docs/specs/xz-file-format.txt and docs/specs/lzma-specification.txt.
pub const xz = @import("xz/root.zig");
/// zlib (RFC 1950) over `flate`: one-shot `encode.compress` and
/// `decode.decompress`, and the streaming `Reader` and `Writer`. Caller-owned
/// buffers, no heap allocation. API: `src/zlib/README.md`. Format:
/// docs/specs/rfc1950-zlib.txt.
pub const zlib = @import("zlib/root.zig");
/// zstd (RFC 8878): one-shot `encode.compress` (levels 1-19) and
/// `decode.decompress`, and the streaming `Reader` and `Writer`, with XXH64
/// frame checksum verification and dictionaries (`zstd.Dictionary`, §5).
/// Caller-owned buffers; only the `*Alloc` pumps allocate, for the call.
/// API: `src/zstd/README.md`. Format: docs/specs/rfc8878-zstd.txt.
pub const zstd = @import("zstd/root.zig");

test {
    _ = bzip2;
    _ = brotli;
    _ = flate;
    _ = snappy;
    _ = gzip;
    _ = lz4;
    _ = zlib;
    _ = zstd;
    _ = xz.encode.Options;
    _ = xz.encode.Level;
    _ = xz.encode.Check;
    _ = xz.encode.Buffer;
    _ = xz.encode.maxCompressedLength;
    _ = xz.encode.compress;
    _ = xz.encode.compressBuffered;
    _ = xz.Writer.Buffer;
    _ = xz.Writer.init;
    _ = xz.Writer.streamAll;
    _ = xz.decode.decompress;
    _ = xz.decode.DecompressError;
    _ = xz.Reader.Buffer;
    _ = xz.Reader.streamOne;
    _ = xz.Reader.streamAll;
    // The consumer surface, spelled the way a consumer spells it: names are
    // reached through the codec namespaces, and nothing is flat at the root.
    _ = brotli.encode.compress;
    _ = brotli.encode.Options;
    _ = brotli.encode.Level;
    _ = brotli.decode.decompress;
    _ = brotli.decode.DecompressError;
    _ = brotli.Reader.streamAll;
    _ = brotli.Writer.streamAll;
    _ = flate.encode.Options;
    _ = flate.decode.decompress;
    _ = flate.Reader.streamAll;
    _ = flate.Writer.streamAll;
    _ = gzip.encode.Options;
    _ = gzip.decode.decompress;
    _ = gzip.Reader.streamAll;
    _ = gzip.Writer.streamAll;
    _ = bzip2.encode.compress;
    _ = bzip2.encode.Options;
    _ = bzip2.encode.Level;
    _ = bzip2.encode.Buffer;
    _ = bzip2.encode.maxCompressedLength;
    _ = bzip2.decode.decompress;
    _ = bzip2.decode.DecompressError;
    _ = bzip2.Reader.streamAll;
    _ = bzip2.Writer.streamAll;
    _ = bzip2.Writer.Buffer;
    _ = lz4.encode.Options;
    _ = lz4.encode.Level;
    _ = lz4.encode.compressBlock;
    _ = lz4.encode.compress;
    _ = lz4.encode.compressBlockLevel;
    _ = lz4.decode.decompressBlock;
    _ = lz4.decode.decompress;
    _ = lz4.decode.decompressBlockBounded;
    _ = lz4.decode.decompressBlockWithHistory;
    _ = lz4.Reader.streamAll;
    _ = lz4.Writer.streamAll;
    _ = snappy.encode.compressBlock;
    _ = snappy.decode.decompressBlock;
    _ = snappy.Reader.streamAll;
    _ = snappy.Writer.streamAll;
    _ = zlib.encode.Options;
    _ = zlib.decode.decompress;
    _ = zlib.Reader.streamAll;
    _ = zlib.Writer.streamAll;
    _ = zstd.encode.Options;
    _ = zstd.encode.Level;
    _ = zstd.encode.Buffer;
    _ = zstd.encode.compressBuffered;
    _ = zstd.encode.compressAlloc;
    _ = zstd.Writer.Buffer;
    _ = zstd.Writer.defaultWindowLog;
    _ = zstd.Writer.streamAllAlloc;
    _ = zstd.decode.max_block_size;
    _ = zstd.decode.decompress;
    _ = zstd.Reader.streamAll;
    try testing.expectEqual(zstd.encode.Level.@"11", zstd.encode.Level.fromInt(11).?);
    try testing.expectEqual(zstd.encode.Level.@"12", zstd.encode.Level.fromInt(12).?);
    try testing.expectEqual(zstd.encode.Level.@"13", zstd.encode.Level.fromInt(13).?);
    try testing.expectEqual(zstd.encode.Level.@"14", zstd.encode.Level.fromInt(14).?);
    try testing.expectEqual(zstd.encode.Level.@"15", zstd.encode.Level.fromInt(15).?);
    try testing.expectEqual(zstd.encode.Level.@"16", zstd.encode.Level.fromInt(16).?);
    try testing.expectEqual(zstd.encode.Level.@"17", zstd.encode.Level.fromInt(17).?);
    try testing.expectEqual(zstd.encode.Level.@"18", zstd.encode.Level.fromInt(18).?);
    try testing.expectEqual(zstd.encode.Level.@"19", zstd.encode.Level.fromInt(19).?);
    try testing.expectEqual(@as(?zstd.encode.Level, null), zstd.encode.Level.fromInt(20));
    testing.refAllDecls(@This());
}
