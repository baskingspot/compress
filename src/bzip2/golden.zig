//! Golden vectors for the bzip2 decoder: the hand-composed minimal streams,
//! the reference suites' vectors, and the libbzip2 sample streams.
//!
//! Provenance, by group:
//!
//! - Hand-composed: the 14-byte empty stream at every level (T5), the
//!   two-block level-1 stream of the research notes (block CRCs 0x1ed863b5
//!   and 0xb9882fd1, combined 0x8438e8bb), the level-9 46,620,000-byte
//!   amplification stream, and a hand-built randomized block (verified
//!   against libbz2 1.0.8 through python3's `bz2`).
//! - dsnet/compress `bzip2/reader_test.go` (BSD-3-Clause, Copyright Joe
//!   Tsai and The Go Authors): MinSymMap, JunkPadding, HelloWorld, the two
//!   block and stream concatenations, NonReversibleBWT, RLE1-1..5,
//!   RLE2-1/2/6, PrefixTrees1..3, PrefixBits2/4/5/7, MinTrees, MaxTrees,
//!   MinTreeSels, InvalidTreeSels1/2, EmptyBlock, and InvalidSymMap. Every
//!   accepted vector's output and every rejected one's verdict was
//!   re-verified with libbz2 1.0.8.
//! - Go compress/bzip2 (BSD-3-Clause, Copyright The Go Authors):
//!   TestReader's inline vectors (hello world, concatenated, 32 B zeros,
//!   1 MiB zeros, the RLE1-stage bytes, issue 8363, issue 13941, the bad
//!   Huffman delta) and testdata fixtures (pass-random1/2, pass-sawtooth,
//!   fail-issue5747) served through the build's `fixtures` module.
//! - libbzip2 1.0.8 sample1..3.bz2 and sample3.ref (bzip2-1.0.6 license,
//!   Copyright Julian R Seward): levels 1, 2, 3 and sample3's output.
//!
//! `just test`, `just fuzz`, and `just bzip2-oracle` judge against these;
//! the base64 fixture files live in `src/bzip2/testdata/` and are listed
//! in build.zig's manifest.

const std = @import("std");
const assert = std.debug.assert;

const repeat = @import("../repeat.zig");

/// One ported or hand-composed stream with its expected output.
pub const Case = struct {
    name: []const u8,
    bytes: []const u8,
    plain: []const u8,
};

/// MSB-first hex decoding at comptime, so the ported vectors keep their
/// reference hex spelling instead of a byte-list transcription.
fn hex(comptime text: []const u8) [text.len / 2]u8 {
    @setEvalBranchQuota(100_000);
    comptime assert(text.len % 2 == 0);
    var bytes: [text.len / 2]u8 = undefined;
    for (&bytes, 0..) |*byte, i| {
        byte.* = std.fmt.parseInt(u8, text[i * 2 ..][0..2], 16) catch unreachable;
    }
    return bytes;
}

/// The 14-byte empty stream at `level`: `BZh<level>`, the end marker, and
/// combined CRC 0 (`C:decompress.c:588-612`; T §2.2.4; T5).
fn emptyStream(comptime level: u8) [14]u8 {
    return .{
        'B',  'Z',  'h',  @as(u8, '0') + level,
        0x17, 0x72, 0x45, 0x38,
        0x50, 0x90, 0,    0,
        0,    0,
    };
}

/// The empty stream family, levels 1 through 9.
pub const empty_streams: [9][14]u8 = blk: {
    var streams: [9][14]u8 = undefined;
    for (&streams, 0..) |*stream, i| stream.* = emptyStream(@intCast(i + 1));
    break :blk streams;
};

/// T §2.2.1.1 — 404 'a's, as dsnet's NonReversibleBWT decodes to.
pub const a404 = repeat.repeatString("a", 404);

/// The randomized stream's 700-byte plaintext: an LCG over ten letters,
/// with no four-run (so its RLE1 image is the plaintext itself). Its masked
/// RLE1 image is what the stream's BWT last column came from.
fn randomizedPlain() [700]u8 {
    @setEvalBranchQuota(50_000);
    var out: [700]u8 = undefined;
    const alphabet = "abcdefghij";
    var x: u32 = 12345;
    var len: usize = 0;
    while (len < out.len) {
        x = (x *% 1103515245 +% 12345) & 0x7fffffff;
        const byte = alphabet[x % alphabet.len];
        if (len >= 3 and
            out[len - 1] == byte and
            out[len - 2] == byte and
            out[len - 3] == byte)
        {
            continue;
        }
        out[len] = byte;
        len += 1;
    }
    return out;
}

/// The plaintext of `randomized_stream`.
pub const randomized_plain = randomizedPlain();

/// D:reader_test.go MinSymMap — a one-symbol block (0x00).
pub const min_sym_map = hex(
    "425a6831314159265359b1f7404b00000040004000200021184682ee48a70a12163ee80960",
);

/// D:reader_test.go JunkPadding — nonzero padding bits are ignored (T6).
pub const junk_padding = hex(
    "425a6831314159265359b1f7404b00000040004000200021184682ee48a70a12163ee80975",
);

/// D:reader_test.go HelloWorld — "Hello, world!" (51 bytes).
pub const hello_world = hex(
    "425a68393141592653598e9a7706000001958060040040060490802000220346210030b041e4" ++
        "b21f3f1772453850908e9a7706",
);

/// D:reader_test.go HelloWorld2B — two blocks, combined CRC 0x93ae990b.
pub const hello_world_two_blocks = hex(
    "425a68393141592653598e9a7706000001958060040040060490802000220346210030b041e4" ++
        "b21f3f3141592653598e9a7706000001958060040040060490802000220346210030b041e4b2" ++
        "1f3f17724538509093ae990b",
);

/// D:reader_test.go HelloWorld2S — two concatenated streams (102 bytes).
pub const hello_world_two_streams = hex(
    "425a68393141592653598e9a7706000001958060040040060490802000220346210030b041e4" ++
        "b21f3f1772453850908e9a7706425a68393141592653598e9a77060000019580600400400604" ++
        "90802000220346210030b041e4b21f3f1772453850908e9a7706",
);

/// Go:compress/bzip2 TestReader "hello world" — "hello world\n".
pub const go_hello_world = hex(
    "425a68393141592653594eece83600000251800010400006449080200031064c4101a7a9a580" ++
        "bb9431f8bb9229c28482776741b0",
);

/// Go:compress/bzip2 TestReader "concatenated files" — two streams.
pub const go_concatenated = hex(
    "425a68393141592653594eece83600000251800010400006449080200031064c4101a7a9a580" ++
        "bb9431f8bb9229c28482776741b0425a68393141592653594eece83600000251800010400006" ++
        "449080200031064c4101a7a9a580bb9431f8bb9229c28482776741b0",
);

/// Go:compress/bzip2 TestReader "32B zeros".
pub const go_zeros_32 = hex(
    "425a6839314159265359b5aa5098000000600040000004200021008283177245385090b5aa50" ++
        "98",
);

/// Go:compress/bzip2 TestReader "1MiB zeros".
pub const go_zeros_1m = hex(
    "425a683931415926535938571ce50008084000c0040008200030cc0529a60806c4201e2ee48a" ++
        "70a12070ae39ca",
);

/// Go:compress/bzip2 TestReader "random data - uses RLE1 stage".
pub const go_random_rle1 = hex(
    "425a6839314159265359d992d0f60000137dfe84020310091c1e280e100e0428010992100948" ++
        "06c0110002e70806402000546034000034000000f2830000032000d3403264049270eb7a9280" ++
        "d308ca06ad28f6981bee1bf8160727c7364510d73a1e123083421b63f031f63993a0f40051fb" ++
        "f177245385090d992d0f60",
);

/// Go:compress/bzip2 issue 8363 — out-of-range selector.
pub const go_issue_8363 = hex(
    "425a68393141592653594eece83600000251800010400006449080200031064c4101a7a9a580" ++
        "bb943117724538509000000000",
);

/// Go:compress/bzip2 issue 13941 — bad block size/origPtr.
pub const go_issue_13941 = hex(
    "425a683131415926535936dc55330063ffc0006000200020a40830008b0008b8bb9229c28481" ++
        "b6e2a998",
);

/// Go:compress/bzip2 "bad huffman delta".
pub const go_bad_huffman_delta = hex(
    "425a6836314159265359b1f7404b000000400040002000217d184682ee48a70a12163ee80960",
);

/// D:reader_test.go PrefixTrees1 — over-subscribed tree, output "03791589269".
pub const prefix_trees_1 = hex(
    "425a6831314159265359952735b900000008007fe0200022b030100307579bc0a705dc914e14" ++
        "242549cd6e40",
);

/// D:reader_test.go PrefixTrees2 — under-subscribed tree, output "071876222607".
pub const prefix_trees_2 = hex(
    "425a683131415926535958fdd3b000000008007fe02000228630100300797bed2c7a82ee48a7" ++
        "0a120b1fba7600",
);

/// D:reader_test.go PrefixTrees3 — invalid symbol pattern.
pub const prefix_trees_3 = hex(
    "425a683131415926535958fdd3b000000008007fe02000228630100300797bed2c7af82ee48a" ++
        "70a120b1fba760",
);

/// D:reader_test.go NonReversibleBWT — 404 a bytes (T11).
pub const non_reversible_bwt = hex(
    "425a68363141592653590100758800000001003000200021b6a0836222271772453850900100" ++
        "7588",
);

/// D:reader_test.go RLE1-1 — count 255 gives 259 copies.
pub const rle1_1 = hex(
    "425a6831314159265359e1fac4400000000400a0000000a0002127a8202b8bb9229c284870fd" ++
        "622000",
);

/// D:reader_test.go RLE1-2 — count 0 gives 4 copies.
pub const rle1_2 = hex(
    "425a6831314159265359e16e657100000244004000200020002127a820538bb9229c284870b7" ++
        "32b880",
);

/// D:reader_test.go RLE1-3 — missing count after four equal bytes.
pub const rle1_3 = hex(
    "425a6831314159265359e16e6571000001840020002000211846e0bb9229c284870b732b88",
);

/// D:reader_test.go RLE1-4 — two runs back to back.
pub const rle1_4 = hex(
    "425a6831314159265359f59a903a000004c40040002000200020a9a082138bb9229c28487acd" ++
        "481d00",
);

/// D:reader_test.go RLE1-5 — run plus a 3-byte literal tail.
pub const rle1_5 = hex(
    "425a6831314159265359f59a903a000002440020002000200021b6a0814e2ee48a70a121eb35" ++
        "2074",
);

/// D:reader_test.go RLE2-1 — a full 100,000-symbol level-1 block.
pub const rle2_1 = hex(
    "425a68313141592653596b4f087c00000001003000200020a408209282e2ee48a70a120d69e1" ++
        "0f80",
);

/// D:reader_test.go RLE2-2 — 100,001 symbols overflow the level-1 block.
pub const rle2_2 = hex(
    "425a6831314159265359d175ea9d00000001003000200020a408109282e2ee48a70a121a2ebd" ++
        "53a0",
);

/// D:reader_test.go RLE2-6 — 32 RUNA/RUNB symbols trip the 2 MiB guard.
pub const rle2_6 = hex(
    "425a68313141592653596b4f087c00000001003000200020a4080000000038bb9229c284835a" ++
        "7843e0",
);

/// D:reader_test.go MinTrees — nGroups 1 is BadTreeCount.
pub const min_trees = hex(
    "425a68313141592653598e9a770600000195806004004006049080100022034625820f2590f9" ++
        "f8bb9229c2848474d3b830",
);

/// D:reader_test.go MaxTrees — nGroups 7 is BadTreeCount.
pub const max_trees = hex(
    "425a68313141592653598e9a7706000001958060040040060490807000220346210030200604" ++
        "00c0801810030200616083c9643e7e2ee48a70a1211d34ee0c",
);

/// D:reader_test.go MinTreeSels — nSelectors 0 is BadSelectorCount.
pub const min_tree_sels = hex(
    "425a68313141592653598e9a770600000195806004004006049080200004068c4200616083c9" ++
        "643e7e2ee48a70a1211d34ee0c",
);

/// D:reader_test.go InvalidTreeSels1 — selector past nGroups.
pub const invalid_tree_sels_1 = hex(
    "425a68313141592653598e9a7706000001958060040040060490802000388018101a312c1079" ++
        "2c87cfc5dc914e142423a69dc180",
);

/// D:reader_test.go InvalidTreeSels2 — selector value 6 with 6 groups.
pub const invalid_tree_sels_2 = hex(
    "425a68313141592653598e9a77060000019580600400400604908060003f901a310801810030" ++
        "20060400c080185820f2590f9f8bb9229c2848474d3b8300",
);

/// D:reader_test.go EmptyBlock — EOB first leaves origPtr >= nblock.
pub const empty_block = hex(
    "425a6831314159265359000000000000004000400020002118460bb9229c28480000000000",
);

/// D:reader_test.go InvalidSymMap — nInUse 0 is BadSymbolMap.
pub const bad_sym_map = hex(
    "425a6831314159265359b1f7404b000000000000",
);

/// D:reader_test.go PrefixBits2 — initial code length 0.
pub const prefix_bits_2 = hex(
    "425a6831314159265359b1f7404b000000400040002000205184682ee48a70a12163ee8096",
);

/// D:reader_test.go PrefixBits4 — length over 20 then back.
pub const prefix_bits_4 = hex(
    "425a6831314159265359b1f7404b000000400040002000227f5555555555fffffffff984682e" ++
        "e48a70a12163ee8096",
);

/// D:reader_test.go PrefixBits5 — length hits zero then back.
pub const prefix_bits_5 = hex(
    "425a6831314159265359b1f7404b000000400040002000227fd5555555557ffffffff984682e" ++
        "e48a70a12163ee8096",
);

/// D:reader_test.go PrefixBits7 — initial code length 21.
pub const prefix_bits_7 = hex(
    "425a6831314159265359b1f7404b0000004000400020002afffffffffe611a0bb9229c284858" ++
        "fba02580",
);

/// HelloWorld with the end marker changed: BadBlockMagic.
pub const bad_end_magic = hex(
    "425a68393141592653598e9a7706000001958060040040060490802000220346210030b041e4" ++
        "b21f3f1672453850908e9a7706",
);

/// HelloWorld with the stored BlockCRC flipped: WrongBlockChecksum.
pub const bad_block_crc = hex(
    "425a68393141592653598f9a7706000001958060040040060490802000220346210030b041e4" ++
        "b21f3f1772453850908e9a7706",
);

/// HelloWorld with the footer combined CRC flipped: WrongStreamChecksum.
pub const bad_stream_crc = hex(
    "425a68393141592653598e9a7706000001958060040040060490802000220346210030b041e4" ++
        "b21f3f1772453850908e9a7707",
);

/// bzip2 -1 of "abcdefghij"*12000 (120,000 B): two blocks, CRCs 0x1ed863b5 and 0xb9882fd1.
pub const two_block_level1 = hex(
    "425a68313141592653591ed863b500138701003ff0200070400c029543099c54151e550547aa" ++
        "82a3e54151854151954151a54151b54151faa0a8e2a0a8e98a0ac9329acab4ed02e0001f4408" ++
        "01ff81000382006026aa86133929078a907b2907d29062520cca41a948372907f29072520e8b" ++
        "b9229c28483596b39b00",
);

// Encoder byte pins: libbzip2 1.0.8's output (`bzip2 -<level> -c`, identical
// to python `bz2.compress`) for the encoder tests. The existing
// `go_hello_world` (level 9 "hello world\n"), `hello_world` (level 9
// "Hello, world!"), and `two_block_level1` above are also reference streams.

/// `bzip2 -1` of "hello world\n".
pub const encode_hello_level1 = hex(
    "425a68313141592653594eece83600000251800010400006449080200031064c" ++
        "4101a7a9a580bb9431f8bb9229c28482776741b0",
);

/// `bzip2 -1` of "aaaa" (RLE1 run of 4, count byte 0).
pub const encode_a4_level1 = hex(
    "425a6831314159265359881233a600000241004000200020002100820b177245385090881233a6",
);

/// `bzip2 -1` of "a" * 259 (RLE1 caps runs at 255, splitting 255 + 4).
pub const encode_a259_level1 = hex(
    "425a68313141592653594bad946c000002c100c00020000008200020aa6d4198c5478bb9229c28482" ++
        "5d6ca3600",
);

/// `bzip2 -9` of "a" * 255 (the 5-symbol 255-run: four bytes plus count 251).
pub const encode_a255_level9 = hex(
    "425a68393141592653598685b5180000000100a00000082000210082831772453850908685b518",
);

/// `bzip2 -9` of "a" * 256 (255-run then a pending 1-run).
pub const encode_a256_level9 = hex(
    "425a6839314159265359efac2e370000008100a0000008200021008293177245385090efac2e37",
);

/// `bzip2 -1` of "abba" * 2501 (nblock 10004, mainSort): the equal-rotation
/// tie order places origPtr at row 3407 (T9).
pub const encode_abba_level1 = hex(
    "425a683131415926535982ddad780006a781003000200020a40834854690a8d2151a42a38bb9229c28" ++
        "48416ed6bc00",
);

/// `bzip2 -1` of "ab" * 60000 (120,000 B): two blocks with the RUNNING-mode
/// pending-run boundary.
pub const encode_ab_level1 = hex(
    "425a6831314159265359f14b8b270061a30100300020003080291942505aa1282e6282b24ca6b35b8322" ++
        "5400271902006000400041481064a151a285471772453850904f568765",
);

/// `bzip2 -9` of "ab" * 60000 (120,000 B): one block.
pub const encode_ab_level9 = hex(
    "425a6839314159265359b24c687e00752f8100300020003080291814495814495c5dc914e14242c931a" ++
        "1f8",
);

/// A level-9 block of 900,000 0xff symbols: 46,620,000 decoded bytes (259 per 5).
pub const amplification_level9 = hex(
    "425a6839314159265359370899bf00000000008000a00020a0288254a94b1772453850903708" ++
        "99bf",
);

/// A hand-built randomized level-1 block (verified with libbz2 1.0.8).
pub const randomized_stream = hex(
    "425a6831314159265359e2552f988000e301003ff02001c000100008001412841040e448a808" ++
        "a60484044a68a0a486a6a88a812480a4c6868624c0666884aa40a4404a8d2453286424644604" ++
        "8449446428a66808640088aa448668a80480aaa684134045240640605280446746888aaaa666" ++
        "8a6660428444446406404a8244404680f31254404840660a6a686aa660a2466aa42a4646848a" ++
        "064a6aaa4606a684044a04891244327484614a6a86840440840aaa8440666a4680846aa60a28" ++
        "a4a0a406408690101520894a808aa0a8a2488a8a2668644a26a086a048046666660aa0604844" ++
        "648406aaaef0044554a48a648806aa0a8a48886606880406a4806a4066a4a644a68a8864444a" ++
        "2a04860448aa410f40540540a88466080a86888a0a064aa80a46808aa8a48a884a4664a68a40" ++
        "4a80a0a68a846a68a08af454474880540464a40868448a0420a28a680844446080648a84692f" ++
        "3466444408744a4a4880644082a40a068446046444440a86a408a660b62ee48a70a121c4aa5f" ++
        "30",
);

/// A small amplification bomb: a level-1 block of 100 `0xff` symbols
/// expands to 5,180 bytes (20 groups of 259); for cheap cap fuzzing.
pub const amplification_tiny = hex(
    "425a683131415926535966e1c6ef00000000008000a00020a0289162ee48a70a120cdc38dde0",
);
/// The plaintext of `go_random_rle1`.
pub const go_random_rle1_plain = hex(
    "92d5652616ac444a4a04af1a8a3964aca0450d43d6cf233bd03233f4ba92f8719e6c2a2bd4f5" ++
        "f88db07ecd0da3a33b263483db9b2c158786ad6363be35d17335ba",
);

/// Malformed stream headers: the wrong level digit and the wrong magic byte.
pub const bad_header_level = [_]u8{ 'B', 'Z', 'h', '0' };
pub const bad_header_magic = [_]u8{ 'B', 'Z', 'x', '9' };
/// `BZh9` followed by six zero bytes where a 48-bit marker should be.
pub const bad_block_magic = hex("425a6839000000000000");
