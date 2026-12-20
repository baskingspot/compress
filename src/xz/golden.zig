//! Golden vectors for the xz decoder: hand-composed minimal Streams, the
//! XZ Utils 5.8.4 `tests/files` good, bad, and unsupported `.xz` vectors
//! (0BSD; committed as single-line base64 under `testdata/` and decoded by
//! the generated `fixtures` module), and the dictionary-corner streams
//! Python's `lzma` wrote.
//!
//! - `empty_streams`: the 32-byte zero-Block Stream for each Check (xz CLI
//!   and Python lzma agree byte for byte).
//! - `hello_streams`: the `"Hello\nWorld!\n"` Stream for each Check (Python
//!   lzma `FORMAT_XZ`, one uncompressed LZMA2 chunk).
//! - `cases`: the fixture table: one-shot `decompress` and the streaming
//!   `streamAll` walk expectations, the latter pinned as coarse success or
//!   `error.ReadFailed` (a `Reader` driven at the boundary records the
//!   detail in `err`).
//! - `encoder_pins`: our own encoder's complete-output pins on three small
//!   inputs at the default options (level `@"1"`, CRC-64). These are
//!   self-consistency pins for our encoder, not liblzma byte-parity vectors.
//! - `small_dict_stream` / `dict6k_stream`: 6,000 bytes of `"0123456789"`
//!   repeated, a 4 KiB and a 6 KiB LZMA2 dictionary, for the `Reader`
//!   `Buffer(dict_len)` success and `DictionaryTooLarge` cases.
//!
//! Provenance: the 70 fixture files are vendored verbatim from XZ Utils
//! 5.8.4 `tests/files/` (0BSD per that directory's README and COPYING); the
//! 51,316-byte `good-1-delta-lzma2.tiff.xz` and the `.lzma`/`.lz` vectors
//! are out of scope and not vendored. Attribution: XZ Utils authors
//! (Lasse Collin and contributors). Every decode test runs the sentinel
//! overrun check (`internal.sentinel`): bytes past the decoded length must
//! stay untouched.

const std = @import("std");
const assert = std.debug.assert;

const fixtures = @import("fixtures");

const repeat = @import("../repeat.zig");
const decode = @import("decode.zig");

/// Comptime hex decoding, so the hand-composed vectors keep their hex
/// spelling instead of a byte-list transcription.
fn hex(comptime text: []const u8) [text.len / 2]u8 {
    @setEvalBranchQuota(200_000);
    comptime assert(text.len % 2 == 0);
    var bytes: [text.len / 2]u8 = undefined;
    for (&bytes, 0..) |*byte, i| {
        byte.* = std.fmt.parseInt(u8, text[i * 2 ..][0..2], 16) catch unreachable;
    }
    return bytes;
}

/// One hand-composed Stream vector: its Check name and its bytes.
pub const StreamCase = struct {
    desc: []const u8,
    source: []const u8,
};

/// The 32-byte zero-Block Stream for each Check (xz-file-format.txt §2.1;
/// xz CLI `xz --check=... -c </dev/null` byte for byte): Header, empty
/// Index (`00 00 00 00` + CRC32), Footer.
pub const empty_streams = [_]StreamCase{
    .{ .desc = "empty-none", .source = &hex(
        "fd377a585a000000ff12d941000000001cdf442106729e7a010000000000595a",
    ) },
    .{ .desc = "empty-crc32", .source = &hex(
        "fd377a585a0000016922de36000000001cdf44219042990d010000000001595a",
    ) },
    .{ .desc = "empty-crc64", .source = &hex(
        "fd377a585a000004e6d6b446000000001cdf44211fb6f37d010000000004595a",
    ) },
    .{ .desc = "empty-sha256", .source = &hex(
        "fd377a585a00000ae1fb0ca1000000001cdf4421189b4b9a01000000000a595a",
    ) },
};

/// The `"Hello\nWorld!\n"` Stream for each Check: a 12-byte Block Header
/// (LZMA2 dict code 0x16 = 8 MiB), one uncompressed LZMA2 chunk `01 00 0c`
/// + the 13 bytes, `00` end marker, three padding zeros, the Check, the
/// Index, and the Footer (Python lzma `FORMAT_XZ`, CRC64 the default).
pub const hello_streams = [_]StreamCase{
    .{ .desc = "hello-none", .source = &hex(
        "fd377a585a000000ff12d9410200210116000000742fe5a301000c48656c6c6f0a" ++
            "576f726c64210a0000000000011d0d8aa55ba106729e7a010000000000595a",
    ) },
    .{ .desc = "hello-crc32", .source = &hex(
        "fd377a585a0000016922de360200210116000000742fe5a301000c48656c6c6f0a" ++
            "576f726c64210a0000000043a3a2150001210d75dca8d29042990d010000000001595a",
    ) },
    .{ .desc = "hello-crc64", .source = &hex(
        "fd377a585a000004e6d6b4460200210116000000742fe5a301000c48656c6c6f0a" ++
            "576f726c64210a00000000ef2e88119d3f96ca0001250d7119c4b61fb6f37d0100" ++
            "00000004595a",
    ) },
    .{ .desc = "hello-sha256", .source = &hex(
        "fd377a585a00000ae1fb0ca10200210116000000742fe5a301000c48656c6c6f0a" ++
            "576f726c64210a000000008e5935e7e13368cd9688fe8f48a0955293676a021562" ++
            "582c7e848dafe13fb04600013d0d2881df34189b4b9a01000000000a595a",
    ) },
};

/// The decoded payload of the hello streams.
pub const hello_plain = "Hello\nWorld!\n";

/// The 457-byte plain text of good-1-lzma2-1..4.xz (the Lorem ipsum fixture
/// payload, `xz -dc`).
const lorem_plain_bytes = hex(
    "4c6f72656d20697073756d20646f6c6f722073697420616d65742c20636f6e736563746574757220" ++
        "6164697069736963696e67200a656c69742c2073656420646f20656975736d6f642074656d706f72" ++
        "20696e6369646964756e74207574200a6c61626f726520657420646f6c6f7265206d61676e612061" ++
        "6c697175612e20557420656e696d200a6164206d696e696d2076656e69616d2c2071756973206e6f" ++
        "737472756420657865726369746174696f6e20756c6c616d636f200a6c61626f726973206e697369" ++
        "20757420616c697175697020657820656120636f6d6d6f646f200a636f6e7365717561742e204475" ++
        "6973206175746520697275726520646f6c6f7220696e20726570726568656e6465726974200a696e" ++
        "20766f6c7570746174652076656c697420657373652063696c6c756d20646f6c6f7265206575200a" ++
        "667567696174206e756c6c612070617269617475722e204578636570746575722073696e74206f63" ++
        "63616563617420637570696461746174200a6e6f6e2070726f6964656e742c2073756e7420696e20" ++
        "63756c706120717569206f666669636961200a6465736572756e74206d6f6c6c697420616e696d20" ++
        "696420657374206c61626f72756d2e200a",
);
pub const lorem_plain: []const u8 = &lorem_plain_bytes;

/// The 6,000-byte plain text of the dictionary-corner streams.
pub const small_dict_plain = repeat.repeatString("0123456789", 600);

/// `"0123456789"` repeated 600 times in an xz Stream with a 4 KiB LZMA2
/// dictionary (Python lzma `FORMAT_XZ`, CRC64).
const small_dict_stream_bytes = hex(
    "fd377a585a000004e6d6b4460200210100000000372797d6e0176f002b5d00180c42926a67bc0ed1" ++
        "3334123b0ce89301af64e81ad8a678d63692e972d4f6aff73273e7179d77b5b12d48000005e9209a" ++
        "355f527f000147f02e0000005966d1d9b1c467fb020000000004595a",
);
pub const small_dict_stream: []const u8 = &small_dict_stream_bytes;

/// The same payload with a 6 KiB LZMA2 dictionary.
const dict6k_stream_bytes = hex(
    "fd377a585a000004e6d6b446020021010100000052402b6ee0176f002b5d00180c42926a67bc0ed1" ++
        "3334123b0ce89301af64e81ad8a678d63692e972d4f6aff73273e7179d77b5b12d48000005e9209a" ++
        "355f527f000147f02e0000005966d1d9b1c467fb020000000004595a",
);
pub const dict6k_stream: []const u8 = &dict6k_stream_bytes;

/// What one decode entry point must do.
pub const Expect = union(enum) {
    /// Decode to exactly these bytes.
    ok: []const u8,
    /// Reject with this specific error.
    fail_with: decode.DecompressError,
};

/// What the streaming `streamAll` walk must do; its coarse error is always
/// `error.ReadFailed` for a refusing fixture.
pub const WalkExpect = union(enum) {
    ok: []const u8,
    fail,
};

/// One fixture case: the one-shot `decompress` expectation and the
/// `streamAll` walk expectation.
pub const Case = struct {
    desc: []const u8,
    source: []const u8,
    expect: Expect,
    walk: WalkExpect,
};

/// The 70 XZ Utils 5.8.4 `tests/files` fixtures and their pinned outcomes.
pub const cases = [_]Case{
    .{
        .desc = "good-0-empty.xz",
        .source = fixtures.good_0_empty_xz,
        .expect = .{ .ok = "" },
        .walk = .{ .ok = "" },
    },
    .{
        .desc = "good-0pad-empty.xz",
        .source = fixtures.good_0pad_empty_xz,
        .expect = .{ .ok = "" },
        .walk = .{ .ok = "" },
    },
    .{
        .desc = "good-0cat-empty.xz",
        .source = fixtures.good_0cat_empty_xz,
        .expect = .{ .ok = "" },
        .walk = .{ .ok = "" },
    },
    .{
        .desc = "good-0catpad-empty.xz",
        .source = fixtures.good_0catpad_empty_xz,
        .expect = .{ .ok = "" },
        .walk = .{ .ok = "" },
    },
    .{
        .desc = "good-1-check-none.xz",
        .source = fixtures.good_1_check_none_xz,
        .expect = .{ .ok = hello_plain },
        .walk = .{ .ok = hello_plain },
    },
    .{
        .desc = "good-1-check-crc32.xz",
        .source = fixtures.good_1_check_crc32_xz,
        .expect = .{ .ok = hello_plain },
        .walk = .{ .ok = hello_plain },
    },
    .{
        .desc = "good-1-check-crc64.xz",
        .source = fixtures.good_1_check_crc64_xz,
        .expect = .{ .ok = hello_plain },
        .walk = .{ .ok = hello_plain },
    },
    .{
        .desc = "good-1-check-sha256.xz",
        .source = fixtures.good_1_check_sha256_xz,
        .expect = .{ .ok = hello_plain },
        .walk = .{ .ok = hello_plain },
    },
    .{
        .desc = "good-1-block_header-1.xz",
        .source = fixtures.good_1_block_header_1_xz,
        .expect = .{ .ok = hello_plain },
        .walk = .{ .ok = hello_plain },
    },
    .{
        .desc = "good-1-block_header-2.xz",
        .source = fixtures.good_1_block_header_2_xz,
        .expect = .{ .ok = hello_plain },
        .walk = .{ .ok = hello_plain },
    },
    .{
        .desc = "good-1-block_header-3.xz",
        .source = fixtures.good_1_block_header_3_xz,
        .expect = .{ .ok = hello_plain },
        .walk = .{ .ok = hello_plain },
    },
    .{
        .desc = "good-2-lzma2.xz",
        .source = fixtures.good_2_lzma2_xz,
        .expect = .{ .ok = hello_plain },
        .walk = .{ .ok = hello_plain },
    },
    .{
        .desc = "good-1-lzma2-1.xz",
        .source = fixtures.good_1_lzma2_1_xz,
        .expect = .{ .ok = lorem_plain },
        .walk = .{ .ok = lorem_plain },
    },
    .{
        .desc = "good-1-lzma2-2.xz",
        .source = fixtures.good_1_lzma2_2_xz,
        .expect = .{ .ok = lorem_plain },
        .walk = .{ .ok = lorem_plain },
    },
    .{
        .desc = "good-1-lzma2-3.xz",
        .source = fixtures.good_1_lzma2_3_xz,
        .expect = .{ .ok = lorem_plain },
        .walk = .{ .ok = lorem_plain },
    },
    .{
        .desc = "good-1-lzma2-4.xz",
        .source = fixtures.good_1_lzma2_4_xz,
        .expect = .{ .ok = lorem_plain },
        .walk = .{ .ok = lorem_plain },
    },
    .{
        .desc = "good-1-lzma2-5.xz",
        .source = fixtures.good_1_lzma2_5_xz,
        .expect = .{ .ok = "" },
        .walk = .{ .ok = "" },
    },
    .{
        .desc = "good-1-3delta-lzma2.xz",
        .source = fixtures.good_1_3delta_lzma2_xz,
        .expect = .{ .fail_with = error.UnsupportedFilter },
        .walk = .fail,
    },
    .{
        .desc = "good-1-empty-bcj-lzma2.xz",
        .source = fixtures.good_1_empty_bcj_lzma2_xz,
        .expect = .{ .fail_with = error.UnsupportedFilter },
        .walk = .fail,
    },
    .{
        .desc = "good-1-arm64-lzma2-1.xz",
        .source = fixtures.good_1_arm64_lzma2_1_xz,
        .expect = .{ .fail_with = error.UnsupportedFilter },
        .walk = .fail,
    },
    .{
        .desc = "good-1-arm64-lzma2-2.xz",
        .source = fixtures.good_1_arm64_lzma2_2_xz,
        .expect = .{ .fail_with = error.UnsupportedFilter },
        .walk = .fail,
    },
    .{
        .desc = "unsupported-check.xz",
        .source = fixtures.unsupported_check_xz,
        .expect = .{ .fail_with = error.UnsupportedCheck },
        .walk = .fail,
    },
    .{
        .desc = "unsupported-block_header.xz",
        .source = fixtures.unsupported_block_header_xz,
        .expect = .{ .fail_with = error.BadPadding },
        .walk = .fail,
    },
    .{
        .desc = "unsupported-filter_flags-1.xz",
        .source = fixtures.unsupported_filter_flags_1_xz,
        .expect = .{ .fail_with = error.UnsupportedFilter },
        .walk = .fail,
    },
    .{
        .desc = "unsupported-filter_flags-2.xz",
        .source = fixtures.unsupported_filter_flags_2_xz,
        .expect = .{ .fail_with = error.UnsupportedFilter },
        .walk = .fail,
    },
    .{
        .desc = "unsupported-filter_flags-3.xz",
        .source = fixtures.unsupported_filter_flags_3_xz,
        .expect = .{ .fail_with = error.UnsupportedFilter },
        .walk = .fail,
    },
    .{
        .desc = "bad-0-backward_size.xz",
        .source = fixtures.bad_0_backward_size_xz,
        .expect = .{ .fail_with = error.BadBackwardSize },
        .walk = .fail,
    },
    .{
        .desc = "bad-0-empty-truncated.xz",
        .source = fixtures.bad_0_empty_truncated_xz,
        .expect = .{ .fail_with = error.Truncated },
        .walk = .fail,
    },
    .{
        .desc = "bad-0-footer_magic.xz",
        .source = fixtures.bad_0_footer_magic_xz,
        .expect = .{ .fail_with = error.BadFooterMagic },
        .walk = .fail,
    },
    .{
        .desc = "bad-0-header_magic.xz",
        .source = fixtures.bad_0_header_magic_xz,
        .expect = .{ .fail_with = error.BadMagic },
        .walk = .fail,
    },
    .{
        .desc = "bad-0-index-1.xz",
        .source = fixtures.bad_0_index_1_xz,
        .expect = .{ .fail_with = error.IndexMismatch },
        .walk = .fail,
    },
    .{
        .desc = "bad-0-nonempty_index.xz",
        .source = fixtures.bad_0_nonempty_index_xz,
        .expect = .{ .fail_with = error.IndexMismatch },
        .walk = .fail,
    },
    .{
        .desc = "bad-0cat-alone.xz",
        .source = fixtures.bad_0cat_alone_xz,
        .expect = .{ .ok = "" },
        .walk = .fail,
    },
    .{
        .desc = "bad-0cat-header_magic.xz",
        .source = fixtures.bad_0cat_header_magic_xz,
        .expect = .{ .ok = "" },
        .walk = .fail,
    },
    .{
        .desc = "bad-0catpad-empty.xz",
        .source = fixtures.bad_0catpad_empty_xz,
        .expect = .{ .ok = "" },
        .walk = .fail,
    },
    .{
        .desc = "bad-0pad-empty.xz",
        .source = fixtures.bad_0pad_empty_xz,
        .expect = .{ .ok = "" },
        .walk = .fail,
    },
    .{
        .desc = "bad-1-block_header-1.xz",
        .source = fixtures.bad_1_block_header_1_xz,
        .expect = .{ .fail_with = error.BadBlockHeader },
        .walk = .fail,
    },
    .{
        .desc = "bad-1-block_header-2.xz",
        .source = fixtures.bad_1_block_header_2_xz,
        .expect = .{ .fail_with = error.BadBlockHeader },
        .walk = .fail,
    },
    .{
        .desc = "bad-1-block_header-3.xz",
        .source = fixtures.bad_1_block_header_3_xz,
        .expect = .{ .fail_with = error.WrongBlockHeaderChecksum },
        .walk = .fail,
    },
    .{
        .desc = "bad-1-block_header-4.xz",
        .source = fixtures.bad_1_block_header_4_xz,
        .expect = .{ .fail_with = error.BadBlockHeader },
        .walk = .fail,
    },
    .{
        .desc = "bad-1-block_header-5.xz",
        .source = fixtures.bad_1_block_header_5_xz,
        .expect = .{ .fail_with = error.BadBlockHeader },
        .walk = .fail,
    },
    .{
        .desc = "bad-1-block_header-6.xz",
        .source = fixtures.bad_1_block_header_6_xz,
        .expect = .{ .fail_with = error.IndexMismatch },
        .walk = .fail,
    },
    .{
        .desc = "bad-1-check-crc32.xz",
        .source = fixtures.bad_1_check_crc32_xz,
        .expect = .{ .fail_with = error.WrongChecksum },
        .walk = .fail,
    },
    .{
        .desc = "bad-1-check-crc32-2.xz",
        .source = fixtures.bad_1_check_crc32_2_xz,
        .expect = .{ .fail_with = error.WrongChecksum },
        .walk = .fail,
    },
    .{
        .desc = "bad-1-check-crc64.xz",
        .source = fixtures.bad_1_check_crc64_xz,
        .expect = .{ .fail_with = error.WrongChecksum },
        .walk = .fail,
    },
    .{
        .desc = "bad-1-check-sha256.xz",
        .source = fixtures.bad_1_check_sha256_xz,
        .expect = .{ .fail_with = error.WrongChecksum },
        .walk = .fail,
    },
    .{
        .desc = "bad-1-index-huge-uncomp.xz",
        .source = fixtures.bad_1_index_huge_uncomp_xz,
        .expect = .{ .fail_with = error.IndexMismatch },
        .walk = .fail,
    },
    .{
        .desc = "bad-2-index-1.xz",
        .source = fixtures.bad_2_index_1_xz,
        .expect = .{ .fail_with = error.IndexMismatch },
        .walk = .fail,
    },
    .{
        .desc = "bad-2-index-2.xz",
        .source = fixtures.bad_2_index_2_xz,
        .expect = .{ .fail_with = error.IndexMismatch },
        .walk = .fail,
    },
    .{
        .desc = "bad-2-index-3.xz",
        .source = fixtures.bad_2_index_3_xz,
        .expect = .{ .fail_with = error.BadPadding },
        .walk = .fail,
    },
    .{
        .desc = "bad-2-index-4.xz",
        .source = fixtures.bad_2_index_4_xz,
        .expect = .{ .fail_with = error.WrongIndexChecksum },
        .walk = .fail,
    },
    .{
        .desc = "bad-2-index-5.xz",
        .source = fixtures.bad_2_index_5_xz,
        .expect = .{ .fail_with = error.BadIndex },
        .walk = .fail,
    },
    .{
        .desc = "bad-3-index-uncomp-overflow.xz",
        .source = fixtures.bad_3_index_uncomp_overflow_xz,
        .expect = .{ .fail_with = error.BadIndex },
        .walk = .fail,
    },
    .{
        .desc = "bad-1-lzma2-1.xz",
        .source = fixtures.bad_1_lzma2_1_xz,
        .expect = .{ .fail_with = error.BadLzma2Reset },
        .walk = .fail,
    },
    .{
        .desc = "bad-1-lzma2-2.xz",
        .source = fixtures.bad_1_lzma2_2_xz,
        .expect = .{ .fail_with = error.BadMatchDistance },
        .walk = .fail,
    },
    .{
        .desc = "bad-1-lzma2-3.xz",
        .source = fixtures.bad_1_lzma2_3_xz,
        .expect = .{ .fail_with = error.BadLzmaProperties },
        .walk = .fail,
    },
    .{
        .desc = "bad-1-lzma2-4.xz",
        .source = fixtures.bad_1_lzma2_4_xz,
        .expect = .{ .fail_with = error.BadLzma2Reset },
        .walk = .fail,
    },
    .{
        .desc = "bad-1-lzma2-5.xz",
        .source = fixtures.bad_1_lzma2_5_xz,
        .expect = .{ .fail_with = error.BadLzma2Reset },
        .walk = .fail,
    },
    .{
        .desc = "bad-1-lzma2-6.xz",
        .source = fixtures.bad_1_lzma2_6_xz,
        .expect = .{ .fail_with = error.BadLzma2Control },
        .walk = .fail,
    },
    .{
        .desc = "bad-1-lzma2-7.xz",
        .source = fixtures.bad_1_lzma2_7_xz,
        .expect = .{ .fail_with = error.CorruptInput },
        .walk = .fail,
    },
    .{
        .desc = "bad-1-lzma2-8.xz",
        .source = fixtures.bad_1_lzma2_8_xz,
        .expect = .{ .fail_with = error.BadLzma2Reset },
        .walk = .fail,
    },
    .{
        .desc = "bad-1-lzma2-9.xz",
        .source = fixtures.bad_1_lzma2_9_xz,
        .expect = .{ .fail_with = error.WrongBlockSize },
        .walk = .fail,
    },
    .{
        .desc = "bad-1-lzma2-10.xz",
        .source = fixtures.bad_1_lzma2_10_xz,
        .expect = .{ .fail_with = error.WrongBlockSize },
        .walk = .fail,
    },
    .{
        .desc = "bad-1-lzma2-11.xz",
        .source = fixtures.bad_1_lzma2_11_xz,
        .expect = .{ .fail_with = error.WrongBlockSize },
        .walk = .fail,
    },
    .{
        .desc = "bad-1-stream_flags-1.xz",
        .source = fixtures.bad_1_stream_flags_1_xz,
        .expect = .{ .fail_with = error.WrongStreamFlags },
        .walk = .fail,
    },
    .{
        .desc = "bad-1-stream_flags-2.xz",
        .source = fixtures.bad_1_stream_flags_2_xz,
        .expect = .{ .fail_with = error.WrongStreamHeaderChecksum },
        .walk = .fail,
    },
    .{
        .desc = "bad-1-stream_flags-3.xz",
        .source = fixtures.bad_1_stream_flags_3_xz,
        .expect = .{ .fail_with = error.WrongStreamFooterChecksum },
        .walk = .fail,
    },
    .{
        .desc = "bad-1-vli-1.xz",
        .source = fixtures.bad_1_vli_1_xz,
        .expect = .{ .fail_with = error.BadVli },
        .walk = .fail,
    },
    .{
        .desc = "bad-1-vli-2.xz",
        .source = fixtures.bad_1_vli_2_xz,
        .expect = .{ .fail_with = error.BadVli },
        .walk = .fail,
    },
    .{
        .desc = "bad-2-compressed_data_padding.xz",
        .source = fixtures.bad_2_compressed_data_padding_xz,
        .expect = .{ .fail_with = error.BadPadding },
        .walk = .fail,
    },
};

/// One of our encoder's own-output pins: the plain input and the complete
/// Stream the encoder emitted for it at the default options (level @"1",
/// CRC-64). These pin our own decisions (raw fallback, LZMA chunk symbol
/// stream, container fields); they are not a liblzma byte-parity contract.
pub const EncoderPin = struct {
    desc: []const u8,
    plain: []const u8,
    source: []const u8,
};

pub const encoder_pins = [_]EncoderPin{
    .{
        .desc = "hello (raw fallback chunk)",
        .plain = &hex("48656c6c6f0a576f726c64210a"),
        .source = &hex(
            "fd377a585a000004e6d6b4460200210110000000a8708e8601000c48656c" ++
                "6c6f0a576f726c64210a00000000ef2e88119d3f96ca0001250d7119c4" ++
                "b61fb6f37d010000000004595a",
        ),
    },
    .{
        .desc = "abcabcabcabcabcabc (LZMA chunk, mode 3)",
        .plain = &hex("616263616263616263616263616263616263"),
        .source = &hex(
            "fd377a585a000004e6d6b4460200210110000000a8708e86e0001100085d" ++
                "00309888aa0207d000001e769d52e8b5247e00012412c525d7221fb6f3" ++
                "7d010000000004595a",
        ),
    },
    .{
        .desc = "deterministic random 64 bytes (raw fallback chunk)",
        .plain = &hex(
            "e13b032e112a32b579080f08b1f7ed4c2e5d3a07f97f21ee232d178a209a" ++
                "f6b5887f66e8092402aa49f2c1551b27fe53266e490db138489ce814d5" ++
                "8d145a8b4f",
        ),
        .source = &hex(
            "fd377a585a000004e6d6b4460200210110000000a8708e8601003fe13b03" ++
                "2e112a32b579080f08b1f7ed4c2e5d3a07f97f21ee232d178a209af6b5" ++
                "887f66e8092402aa49f2c1551b27fe53266e490db138489ce814d58d14" ++
                "5a8b4f00b7ecd6a30374085900015840e72338241fb6f37d0100000000" ++
                "04595a",
        ),
    },
};
