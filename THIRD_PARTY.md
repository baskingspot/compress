# Third-party notices

compress is MIT (`LICENSE`). This file lists every port, vendored artifact,
and dependency with a license that is not ours.

## Ports

- `src/snappy/encode.zig`: a port of the algorithm in klauspost/compress
  (BSD-3-Clause) `encodeBlockSnappyGo64K`, itself descended from the
  Snappy-Go reference encoder. The algorithm is ported, not the code.
  Attribution: Copyright klauspost/compress contributors,
  https://github.com/klauspost/compress (s2/encode_all.go).
- `src/lz4/encode.zig`: follows the fast match-finding algorithm in
  pierrec/lz4 v4.1.34 (BSD-3-Clause) `internal/lz4block/block.go`: the
  six-byte hash, three candidate positions per load, 16-bit position table,
  occupancy bitmap, and eight-byte match extension. The three-position scan
  reserves two positions to preserve the specification's last-match margin.
  Attribution: Copyright the pierrec/lz4 contributors,
  https://github.com/pierrec/lz4.
- `src/lz4/hc.zig`: a port of the high-compression algorithms in lz4/lz4
  v1.10.0 (BSD-2-Clause) `lib/lz4hc.c`: `LZ4MID_compress` (level 2) and
  `LZ4HC_compress_hashChain` (levels 3-9) and `LZ4HC_compress_optimal`
  (levels 10-12), including the hash/chain search, lazy match selection,
  pattern analysis, the optimal parser, and the token encoder. The algorithm
  is ported, not the code; independent-block output is byte-compared against
  the pinned C seat. Attribution: Copyright (C) 2011-2020, Yann Collet,
  https://github.com/lz4/lz4.
- `src/flate/encode.zig`: a port of the algorithm in klauspost/compress
  (BSD-3-Clause) `flate/level1.go` (`fastEncL1`) and `flate/fast_encoder.go` —
  the single-slot `[1 << 15]` table, the 5-byte hash and its `prime5bytes`,
  the accelerating skip, the 4-byte confirm, the backward extension, and the
  258/255 match split. The algorithm is ported, not the code. Attribution:
  Copyright klauspost/compress contributors,
  https://github.com/klauspost/compress.
- `src/flate/encode.zig` (level 6) and `src/flate/dynamic.zig`: ports of the
  algorithms in klauspost/compress (BSD-3-Clause) `flate/level6.go`
  (`fastEncL6`: the two hash tables, the accelerating skip, the candidate
  arbitration, the end-of-match check), `flate/huffman_code.go` (the
  length-limited tree construction), and `flate/huffman_bit_writer.go` (the
  codegen, the dynamic header, the cost model, the stored/fixed/dynamic
  dispatch). The algorithm is ported, not the code; the level-6 oracle check
  compares the bytes against the pinned module (`scripts/klauspost_flate`).
  Attribution: Copyright klauspost/compress contributors,
  https://github.com/klauspost/compress.
- `src/snappy/golden.zig` golden fixtures: ported from golang/snappy
  (BSD-3-Clause) `TestDecode`, `TestDecodeCopy4`, and `TestDecodeLengthOffset`
  tables. Attribution: Copyright the Go Authors,
  https://github.com/golang/snappy (decode_test.go).
- `src/flate/golden.zig` golden fixtures: ported from golang/go
  (BSD-3-Clause) `src/compress/flate/flate_test.go` (`TestStreams`,
  `TestTruncatedStreams`), `inflate_test.go` (`TestReaderTruncated`), and
  `deflate_test.go` (`deflateTests`, as decode goldens), plus two
  preset-dictionary streams generated with python3's `zlib` (the C
  reference, `compressobj(..., zdict=...)`) and the dictionaries they were
  built against. Attribution: Copyright the Go Authors,
  https://github.com/golang/go; Jean-loup Gailly and Mark Adler (zlib).
- `src/flate/testdata/huffman-*`: the nine `.in`/`.golden` pairs vendored
  verbatim from golang/go (BSD-3-Clause)
  `src/compress/flate/testdata/`. Attribution: Copyright the Go Authors,
  https://github.com/golang/go.
- `src/gzip/golden.zig` golden fixtures: ported from golang/go
  (BSD-3-Clause) `src/compress/gzip/gunzip_test.go` (`gunzipTests`,
  `TestTruncatedStreams`, `TestIssue6550`, `TestMultistreamFalse`,
  `TestNilStream`, `TestCVE202230631`) and `gzip_test.go` (`TestEmpty`,
  `TestWriterFlush`, as policy fixtures), plus Zig 0.16 std's in-tree gzip
  container tests (`std/compress/flate/Decompress.zig`, MIT) as decoder
  goldens and divergence pins. Attribution: Copyright the Go Authors,
  https://github.com/golang/go; Zig std contributors.
- `src/gzip/testdata/issue6550.gz.base64`: vendored verbatim from golang/go
  (BSD-3-Clause) `src/compress/gzip/testdata/issue6550.gz.base64` — the
  decompression-hang regression's input. Attribution: Copyright the Go
  Authors, https://github.com/golang/go.
- `src/zlib/golden.zig` golden fixtures: ported from golang/go
  (BSD-3-Clause) `src/compress/zlib/reader_test.go` (`zlibTests`, whose own
  comment records that the golden bytes came from the C reference's
  `zpipe.c`), plus Zig 0.16 std's in-tree zlib container tests
  (`std/compress/flate/Decompress.zig`, MIT) as decoder goldens and
  divergence pins (the fixed and dynamic members are std's gzip bodies with
  zlib's framing), and the C-reference emissions verified through python3's
  `zlib`. Attribution: Copyright
  the Go Authors, https://github.com/golang/go; Zig std contributors; Jean-loup
  Gailly and Mark Adler (zlib, the `78 3f` corner emission and the dictionary
  vector's DICTID check).
- `src/brotli/huffman.zig`: the two-level decode table's proven size ceiling
  (`max_table_size_by_block`) and the code-length prefix tables
  (`cl_prefix_length`/`cl_prefix_value`) are transcribed from google/brotli
  v1.2.0 (MIT) `c/dec/huffman.c` (`kMaxHuffmanTableSize`,
  `kCodeLengthPrefixLength`/`Value`). The tables themselves are built by this
  package's own two-pass construction, verified against that ceiling.
  Attribution: Copyright the Brotli Authors,
  https://github.com/google/brotli.
- `src/brotli/dictionary.bin`, `src/brotli/dictionary_data.zig`,
  `src/brotli/dictionary.zig`: the static dictionary (122,784 bytes) and the
  121 word transforms, generated from RFC 7932's Appendix A hex and Appendix B
  table by `scripts/brotli_dictionary_gen.py` — the vendored RFC text is the
  only data source. The transforms' deduplicated representation (the
  length-prefixed prefix/suffix pool, the pool-offset map, the
  `[prefix id, elementary transform, suffix id]` triplets, and the
  `cutOffTransforms` table) and the transform arithmetic (Ferment's case-flip
  semantics, `BrotliTransformDictionaryWord`) follow google/brotli v1.2.0
  (MIT) `c/common/transform.c`/`transform.h`. The generator and the port were
  written from the RFC; the reference is the differential oracle. Attribution:
  Copyright the Brotli Authors, https://github.com/google/brotli; the RFC's
  authors for the data.
- `src/brotli/encode.zig`, `encode_match.zig`, `encode_huffman.zig`,
  `encode_bits.zig`, `encode_math.zig`, `encode_params.zig`,
  `encode_fragment.zig`, `encode_fragment_common.zig`,
  `encode_fragment_two_pass.zig`, `encode_dict.zig`, `encode_dict_data.zig`,
  `encode_dict_lut.zig`, `encode_dict_lut_data.zig`,
  `encode_dict_lut.bin.base64`, `encode_static_data.zig`,
  `encode_dict.bin.base64`, `encode_high.zig`, `encode_hasher.zig`,
  `encode_blocks.zig`, `encode_hq_blocks.zig`, `encode_zopfli.zig`,
  `encode_bitstream.zig`, `encode_context.zig`, and `Writer.zig`: the brotli
  encoder at the reference's q0-q11 classes is ported from google/brotli
  v1.2.1 (MIT) `c/enc/` (`encode.c`, `compress_fragment.c`,
  `compress_fragment_two_pass.c`, `brotli_bit_stream.c`,
  `block_encoder_inc.h`, `entropy_encode.c`, `entropy_encode_static.h`,
  `hash.h`, `hash_base.h`, `hash_longest_match_quickly_inc.h`,
  `hash_longest_match_inc.h`, `hash_longest_match64_inc.h`,
  `hash_longest_match_simd_inc.h`, `hash_longest_match64_simd_inc.h`,
  `hash_forgetful_chain_inc.h`, `hash_to_binary_tree_inc.h`,
  `matching_tag_mask.h`, `find_match_length.h`, `backward_references.c`,
  `backward_references_inc.h`, `backward_references_hq.c`, `literal_cost.c`,
  `utf8_util.c`, `metablock.c`, `metablock_inc.h`, `block_splitter.c`,
  `block_splitter_inc.h`, `cluster.c`, `cluster_inc.h`, `histogram.c`,
  `histogram_inc.h`, `bit_cost.c`, `bit_cost_inc.h`, `static_dict.c`,
  `static_dict_lut.h`, `static_dict_lut_inc.h`, `command.h`, `prefix.h`,
  `quality.h`, `params.h`, `fast_log.c`, `dictionary_hash.c`/
  `dictionary_hash_inc.h`, `encoder_dict.c`) and `c/tools/brotli.c`'s
  window/chunk rules. The fast static-dictionary table is generated from the
  shipped dictionary and NDBITS by `scripts/brotli_encoder_dict_gen.py`; the
  full static-dictionary LUT is generated by
  `scripts/brotli_encoder_static_lut_gen.py`; the static entropy tables are
  transcribed from `entropy_encode_static.h` and `encode.c`. The source of
  record tag is v1.2.1: the flake's nixpkgs resolves brotli 1.2.1, and
  google/brotli's `c/enc` and `c/tools` are byte-for-byte identical between
  v1.2.0 and v1.2.1 (only the decoder's T9 fix and the version header
  moved; the two CLIs emit identical bytes on the research's 132-row sweep).
  Attribution: Copyright the Brotli Authors, https://github.com/google/brotli.
- `src/bzip2/`: the decoder follows libbzip2 1.0.8 (bzip2-1.0.6 license)
  `decompress.c`, `huffman.c`, `bzlib.c`, `bzlib_private.h`, `crctable.c`,
  and `randtable.c`: the framing and tree layers, the
  `BZ2_hbCreateDecodeTables` construction and `GET_MTF_VAL` loop, the
  inverse-BWT link walk, the RLE1 state machine, the randomized-block mask
  schedule, and the CRC-32/BZIP2 kernel. The encoder follows the same
  release's `blocksort.c` (the `fallbackSort` and `mainSort` cyclic BWT
  sorts and their tie order), `compress.c` (the bit writer, MTF/RLE2 symbol
  generation, selector/tree optimization, and block/stream emission),
  `huffman.c` (`BZ2_hbMakeCodeLengths` and `BZ2_hbAssignCodes`), and
  `bzlib.c` (the RLE1 encode state machine and block boundary rules). The
  algorithms are ported, not the code. Attribution: Copyright (C) 1996-2019
  Julian R Seward, https://sourceware.org/bzip2/.
- `src/bzip2/golden.zig` golden fixtures: ported from dsnet/compress
  (BSD-3-Clause) `bzip2/reader_test.go` (minimal symbol maps, JunkPadding,
  HelloWorld, the two block/stream concatenations, NonReversibleBWT,
  RLE1-1..5, RLE2-1/2/6, PrefixTrees1..3, PrefixBits2/4/5/7, MinTrees,
  MaxTrees, MinTreeSels, InvalidTreeSels1/2, EmptyBlock, InvalidSymMap) and
  golang/go (BSD-3-Clause) `src/compress/bzip2/bzip2_test.go` (`TestReader`
  inline vectors and issue 5747/8363/13941 regressions). Attribution:
  Copyright Joe Tsai and The Go Authors, https://github.com/dsnet/compress;
  Copyright the Go Authors, https://github.com/golang/go.
- `src/bzip2/testdata/`: `pass-random1/2`, `pass-sawtooth`, and
  `fail-issue5747` vendored from golang/go (BSD-3-Clause)
  `src/compress/bzip2/testdata/`; `max-tree-sels.bz2` from dsnet/compress
  (BSD-3-Clause) `bzip2/reader_test.go`; `sample1..3.bz2` and `sample3.ref`
  from libbzip2 1.0.8 (bzip2-1.0.6 license). Attribution: Copyright the Go
  Authors, https://github.com/golang/go; Copyright Joe Tsai and The Go
  Authors, https://github.com/dsnet/compress; Copyright (C) 1996-2019 Julian
  R Seward, https://sourceware.org/bzip2/.
- `src/flate/decode.zig` lineage: the two-level Huffman decode table (a
  9-bit primary table plus a chained chase for longer codes) follows the
  algorithm in zlib's `doc/algorithm.txt` (zlib license, studied), as used by
  Zig std's `std.compress.flate.Decompress.zig` (MIT, in-tree, studied).
  Reimplemented in this package's shape — wire-bit orientation, table
  packing, chain layout, and the completeness rules are ours; no code copied.
- `src/zstd/` encoder (`match_compress.zig`, `dfast_compress.zig`,
  `lazy_compress.zig`, `opt_compress.zig`, `post_split.zig`,
  `split_compress.zig`, `block_compress.zig`, `literals_compress.zig`,
  `sequences_compress.zig`, `fse_compress.zig`, `huff0_compress.zig`, and
  the writer inverses in `bits.zig`): a port of the algorithms in
  facebook/zstd v1.5.7 (BSD-3-Clause or GPLv2) — the fast/dfast match
  finders (`zstd_fast.c`, `zstd_double_fast.c`), the greedy/lazy/lazy2/
  btlazy2 finders (`zstd_lazy.c`), the optimal parser and `btultra` price
  model, including `btultra2`'s two-pass first block (`zstd_opt.c`), the
  block emission ladder and post-sequence block
  splitter/entropy estimator (`zstd_compress.c`), the pre-block splitter
  (`zstd_preSplit.c`), the literals and sequences sections
  (`zstd_compress_literals.c`, `zstd_compress_sequences.c`), the FSE
  normalize/table builder and description writer (`fse_compress.c`), and the
  Huffman tree builder, tree-description writer, optimal-depth search, and
  streams (`huf_compress.c`), including the hash primes and the FSE rounding
  table (`rtbTable`). The algorithm is ported, not the code; `encode.zig` and
  `Writer.zig` follow the same reference's frame-header and block-chain
  emission (`ZSTD_writeFrameHeader`, `ZSTD_compressContinue_internal`).
  Attribution: Copyright (c) Meta Platforms, Inc. and affiliates,
  https://github.com/facebook/zstd.
- `src/zstd/xxh64.zig`: a port of the XXH64 algorithm following Zig std's
  `std/hash/xxhash.zig` (MIT; itself the xxHash reference, public domain at
  github.com/Cyan4973/xxHash) with one deliberate change: the running byte
  count is `u64`, where std's is a `usize` that wraps past 2^32 on 32-bit
  targets. The algorithm is ported with the change; the attribution covers
  the reference. std's `XxHash64` stays in the tests as the differential
  oracle.
- `src/xz/testdata/*.xz.base64`: the 70 small `good-*`, `bad-*`, and
  `unsupported-*` `.xz` vectors vendored verbatim from XZ Utils 5.8.4
  (0BSD; `tests/files/README` and `COPYING`) `tests/files/`, excluding the
  51,316-byte `good-1-delta-lzma2.tiff.xz` and the `.lzma`/`.lz` vectors.
  Attribution: Copyright the XZ Utils authors (Lasse Collin and
  contributors), https://tukaani.org/xz/.
- `src/xz/lzma2.zig`, `src/xz/lzma.zig`, `src/xz/frame.zig`,
  `src/xz/lzma2_encode.zig`, `src/xz/lzma_encode.zig`,
  `src/xz/range_encode.zig`, `src/xz/match_encode.zig`,
  `src/xz/stream_encode.zig`: the LZMA2 chunk wire format and reset state
  machine, and the LZMA1 core (both directions), follow the public LZMA
  specification (docs/specs/lzma-specification.txt) and, where the vendored
  xz specification leaves filter-specific data out of scope, the reference
  liblzma 5.8.4 (0BSD) `src/liblzma/lzma/lzma2_decoder.c`,
  `src/liblzma/lzma/lzma2_encoder.c`, `src/liblzma/lzma/lzma_decoder.c`,
  `src/liblzma/rangecoder/range_decoder.h`, and
  `src/liblzma/rangecoder/range_encoder.h`. The code is a reimplementation;
  attribution: Copyright the XZ Utils authors, https://tukaani.org/xz/.
- `src/flate/encode.zig` persistent `FinderTable`: the `Lookup`/persistent-chain
  design in Zig std's `std.compress.flate` (MIT) is studied, not copied
  (absolute wrapping positions).

## Vendored specs (`docs/specs/`)

Verbatim spec text, fetched once with provenance recorded in the directory
`README.md`. IETF RFCs are freely distributed. The Snappy format and framing
descriptions come from google/snappy (BSD-3-Clause). The LZ4 block format
description and the LZ4 frame format description come from lz4/lz4
(BSD-2-Clause).

## Studied, not copied

Reference implementations read or run to settle behavior. No code is copied from
them; the rows are here so the debt is visible.

- `src/lz4/`: the reference C library through Python `lz4` 4.4.5 (liblz4
  1.9.4), the pinned nixpkgs liblz4 1.10.0 C seat (`scripts/lz4_c`) and CLI,
  pierrec/lz4 v4.1.34 (BSD-3-Clause), and lz4_flex 0.14.2 (MIT) run as block
  and frame oracles. The Rust seat is the consumer's interop target:
  `scripts/lz4_flex` pins the crate in `Cargo.lock` and calls
  `block::compress_into`, `block::decompress_into`, `frame::FrameEncoder`, and
  `frame::FrameDecoder`. No decoder code is copied.
- `src/gzip/`, `src/zlib/`: klauspost/compress (BSD-3-Clause) `gzip/` and `zlib/`,
  the Go stdlib containers over the klauspost flate engine, for the header and
  trailer emission policy and where the checksum is computed.
- `src/gzip/crc32.zig`, `src/zlib/adler32.zig`: ebiggers/libdeflate (MIT)
  `lib/crc32.c`, `lib/adler32.c`, `lib/gzip_compress.c`, `lib/gzip_decompress.c`,
  for the checksum function shape and the single-member boundary reported to the
  caller. zlib-ng (zlib license) `crc32.c`, `adler32.c`, `arch/**`, `zutil.h` for
  the kernel dispatch landscape and the gzip OS byte survey.
- `src/gzip/`, `src/zlib/`: Zig std's container handling in
  `std.compress.flate` (MIT), studied for its decoder laxness (no trailer or
  FCHECK verification, no reserved-bit check), which the tests pin as
  divergences.
- `src/zstd/`: the reference zstd C library and CLI v1.5.7 (BSD-3-Clause or
  GPLv2) as the encoder port's source (the port row above) and as the
  behavior oracle for both directions; klauspost/compress (BSD-3-Clause)
  `zstd/` for its error vocabulary, the level-1 encoder decisions it makes
  differently, and the strict-window
  decoder behind `just zstd-oracle`; Zig std's zstd decoder (MIT) for its
  `ReverseBitReader`, and for the unverified checksum and rejected dictionary
  frames that the tests pin as divergences.
- madler/zlib's emission rules were verified through python3's `zlib` and `gzip`
  modules (PSF) used as a CLI oracle. Nothing is vendored.

## Dependencies

- fastmem (`https://github.com/baskingspot/fastmem`, MIT): the blessed
  memory-copy primitive for codec hot paths. Pinned in `build.zig.zon`.
- testingx (`https://github.com/baskingspot/testingx`, MIT): the plain-text
  test runner, the local benchmark harness behind `zig build bench`, and the
  comptime fixtures. Pinned in `build.zig.zon`, lazy. The fuzz path
  (`-Dfuzz`) uses the default runner. Used by the test and bench steps only,
  never by codecs.
