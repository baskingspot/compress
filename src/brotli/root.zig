//! brotli (RFC 7932) in pure Zig: the complete decoder — the bit reader
//! (`bits.zig`), the stream header and meta-block ladder (`frame.zig`), the
//! two prefix code forms and their decode tables (`huffman.zig`), the context
//! modes and maps (`context.zig`), the distance layer (`distance.zig`), the
//! command stream (`command.zig`), and the static dictionary with its word
//! transforms (`dictionary.zig`) — with `decode.zig` completing the one-shot
//! `decompress` and `Reader.zig` the streaming form over `std.Io`; and the
//! encoder at the reference's `q0` through `q11` classes (`encode*.zig` and
//! `Writer.zig`). Imports only `std` and `fastmem`; the decoder and the
//! `q0`-`q3` encoders allocate nothing, and the `q4`-`q11` encoders allocate
//! their working state from `encode.Options.allocator`.
//!
//! Format: docs/specs/rfc7932-brotli.txt. API: README.md.

const std = @import("std");
const testing = std.testing;

const bits = @import("bits.zig");
const command = @import("command.zig");
const context = @import("context.zig");
const dictionary = @import("dictionary.zig");
const distance = @import("distance.zig");
const frame = @import("frame.zig");
const huffman = @import("huffman.zig");

/// One-shot decompression: `decompress` and its error set,
/// `DecompressError`.
pub const decode = @import("decode.zig");
/// One-shot compression: `compress`, `maxCompressedLength`, the encoder's
/// `Options` and `Level` (qualities 0..11).
pub const encode = @import("encode.zig");
/// Streaming decompression: `Reader`, its `Buffer`, and `streamAll`.
pub const Reader = @import("Reader.zig");
/// Streaming compression: `Writer`, its `Buffer`, and `streamAll` — the
/// encoder's qualities 0..11 over an `Io.Writer`.
pub const Writer = @import("Writer.zig");

test {
    _ = bits;
    _ = command;
    _ = context;
    _ = decode;
    _ = encode;
    _ = @import("encode_bits.zig");
    _ = @import("encode_bitstream.zig");
    _ = @import("encode_blocks.zig");
    _ = @import("encode_context.zig");
    _ = @import("encode_dict.zig");
    _ = @import("encode_dict_lut.zig");
    _ = @import("encode_hasher.zig");
    _ = @import("encode_high.zig");
    _ = @import("encode_hq_blocks.zig");
    _ = @import("encode_zopfli.zig");
    _ = @import("encode_fragment.zig");
    _ = @import("encode_fragment_common.zig");
    _ = @import("encode_fragment_two_pass.zig");
    _ = @import("encode_huffman.zig");
    _ = @import("encode_match.zig");
    _ = @import("encode_math.zig");
    _ = @import("encode_params.zig");
    _ = @import("encode_static_data.zig");
    _ = dictionary;
    _ = distance;
    _ = frame;
    _ = huffman;
    _ = Reader;
    _ = Writer;
    _ = @import("golden.zig");
    _ = @import("fuzz.zig");
    testing.refAllDecls(@This());
}
