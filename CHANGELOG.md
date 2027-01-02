# Changelog

All notable changes to compress are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- `zstd.encode.Level` gains `@"16"`, `@"17"`, `@"18"`, and `@"19"`: the
  optimal parser across every size class, with `btultra2`'s two-pass first
  block wherever the row selects it (the two-pass seeds the price model and
  re-parses the first block), literals floor 8, and minGain shift 8,
  byte-identical to the pinned CLI's `zstd -16` through `zstd -19` file form
  up to each level's job size (16 MiB at level 16, 32 MiB at levels 17-19).
  `encode.Buffer` stays 68,437,636 B for `.@"16"`-`.@"18"` and grows to
  85,214,852 B at `.@"19"` through a shared table pool holding the
  1<<24-entry chain table; `Writer.Buffer` reaches 93,865,608 B at
  `(.@"19", 23)` (73.5 MiB at `(.@"17"/.@"18", 23)`), and
  `Writer.defaultWindowLog` is 22 at level 16 and 23 at levels 17-19.
  `encode.compress` returns `error.BufferRequired` for levels 4-19, and a
  dictionary at levels 4-19 returns `error.DictionaryUnsupported`. Levels 20
  and up remain unrepresentable.
- `brotli.encode.Level` gains `@"10"` and `@"11"`: the reference's optimal-parse
  zopfli classes (the H10 binary-tree hasher, the zopfli dynamic program with
  one or five start candidates and one or two passes, the high-quality
  cluster/map block splitter, the NPOSTFIX/NDIRECT search, and the full
  static-dictionary lookup), byte-identical to the pinned CLI's file form like
  q0-q9. `Options.allocator` is now required for q4-q11; q10/q11 allocate
  per-input-block and per-meta-block working arrays from it and free them
  before `compress` returns or in `Writer.finish`/`Writer.deinit`. The
  q4-q9 levels' bytes and allocations are unchanged.
- `zstd.encode.Level` gains `@"13"`, `@"14"`, and `@"15"`: btlazy2 in the
  default class, `btopt` (with the post-sequence block splitter above
  64 KiB) in the <= 256 KiB and <= 128 KiB classes, and `btultra`
  (fractional price weights, extra literal lookahead, the Huffman
  optimal-depth search, literals floor 16, minGain shift 7) in the <= 16 KiB
  class, byte-identical to the pinned CLI's `zstd -13`, `-14`, and `-15` file
  form up to each level's 16 MiB job size. `encode.Buffer` and
  `Writer.Buffer` grow to about 48.8-65.3 MiB and 53.1-69.5 MiB at levels
  13-15 (the row tag table overlays the chain table from level 13);
  `encode.compress` returns `error.BufferRequired` for levels 4-15, and a
  dictionary at levels 4-15 returns `error.DictionaryUnsupported`. Levels 16
  and up remain unrepresentable.
- `zstd.encode.Level` gains `@"11"` and `@"12"`: lazy2 in the default size
  class, btlazy2 in the <= 256 KiB and <= 128 KiB classes, and the `btopt`
  optimal parser (with level 12's minMatch 3 HC3 table) in the <= 16 KiB
  class, byte-identical to the pinned CLI's `zstd -11` and `zstd -12` file
  form up to each level's 16 MiB job size. `encode.Buffer` and
  `Writer.Buffer` grow to about 42.8 MiB and 47.1 MiB at level 12 for the
  optimal parser's state and the wider level-12 tables; `encode.compress`
  returns `error.BufferRequired` for levels 4-12, and a dictionary at levels
  4-12 returns `error.DictionaryUnsupported`. Levels 13 and up remain
  unrepresentable.
- `zstd.encode.Level` gains `@"4"` through `@"10"`: the greedy, lazy, lazy2,
  and btlazy2 encoder classes (with level 4's dfast/greedy size-class
  crossover) across all four `clevels.h` size classes, byte-identical to the
  pinned CLI's `zstd -4` through `zstd -10` file form up to each level's job
  size (8 MiB at levels 3-8, 16 MiB at levels 9-10). The row and hash-chain
  match finders, btlazy2's binary tree, the sequence cost model, the
  by-chunks pre-splitters, and the whether-strategy switches are ported from
  v1.5.7; levels 1-3 keep their bytes. `encode.compress` returns
  `error.BufferRequired` for levels 4-10 (their workspaces exceed the ~2 MiB
  stack budget), while `compressBuffered`, `compressAlloc`,
  `Writer.streamAll`, and `Writer.streamAllAlloc` cover every implemented
  level.
- `zstd.encode.Buffer(max_level)` and `zstd.Writer.Buffer(max_level,
  window_log)` extend their finder-table capacity to levels 4-10 (up to
  about 21.6 MiB for `.@"10"`), and `Writer.defaultWindowLog` returns the
  default row's window for every level (19, 20, 21 for levels 3-8, 22 for
  levels 9-10). A dictionary at levels 4-10 is refused with
  `error.DictionaryUnsupported` (including `Writer.streamAll` and
  `Writer.streamAllAlloc`, whose error sets gain that name); levels 1-3
  keep their dictionary parity.
- `brotli.encode.Level` and `brotli.encode.Options`: quality classes `@"0"`
  through `@"9"` for the brotli encoder, defaulting to `@"3"` (the previous
  bytes and speed). `brotli.encode.compress`, `brotli.Writer.init`, and
  `brotli.Writer.streamAll` take `Options`; the one-shot is byte-identical to
  the CLI's file form at each of q0-q9, and `Level.fromInt` returns `null`
  for the unimplemented q10 and q11. `Options.allocator` is required for
  `q4`-`q9` (setup allocation, freed before returning; `error.AllocatorRequired`
  when null, `error.OutOfMemory` on failure); `q0`-`q3` stay zero-allocation.
  `Writer.init` now returns `error{ AllocatorRequired, OutOfMemory }!Writer`,
  `Writer.streamAll` adds those two errors, and `Writer.deinit` frees a
  q4-q9 writer abandoned before `finish`.
- `zstd.encode.Level` gains `@"2"`: fast in the default, <= 128 KiB, and
  <= 16 KiB size classes (minMatch 4 in the tiny class) and dfast in the
  <= 256 KiB class, byte-identical to the pinned CLI's `zstd -2` file form up
  to the level's 4 MiB job size. Levels 1 and 3 keep their bytes; the fast
  strategy's `fromBorders` pre-splitter is now ported too, closing level-1/
  level-2 parity on split-triggering inputs.
- `zstd.encode.Buffer(comptime max_level)`, `zstd.encode.compressBuffered(comptime
  max_level, ...)`, and `zstd.encode.compressAlloc`: level-capacity encoder
  buffers (sized for every level <= `max_level`, dictionary-attach widths
  included) and an allocator one-shot pump that works for every implemented
  level. `zstd.encode.compress` returns `error.BufferRequired` for a level whose
  workspace exceeds its stack budget, and `error.DictionaryUnsupported` for a
  dictionary at a level whose dictionary path has not landed.
- `zstd.Writer.Buffer(comptime max_level, comptime window_log)`,
  `zstd.Writer.init`, and `zstd.Writer.streamAll` take the level capacity;
  `zstd.Writer.level2_default_window_log` is 20, and `defaultWindowLog` covers
  all three levels.
- `xz.decode.decompress` and the streaming `xz.Reader` (`Reader.init`,
  `Reader.Buffer`, `Reader.DefaultBuffer`, `Reader.streamOne`, `Reader.streamAll`)
  for `.xz` Streams: a single LZMA2 filter per Block, all four defined Checks
  verified (None, CRC-32, CRC-64, SHA-256), Index and Footer verification,
  concatenated Streams and Stream Padding in `streamAll`, and named errors for
  reserved Checks, unsupported filters, and corrupted metadata.
- `xz.encode.compress` (level 0 stack form), `xz.encode.compressBuffered`,
  `xz.encode.maxCompressedLength`, `xz.encode.Options` / `Level` (CLI
  fast-mode classes 0-3) / `Check` (None, CRC-32, CRC-64, SHA-256; CRC-64
  default), `xz.encode.Buffer`, and the streaming `xz.Writer` (`init`,
  `finish`, `streamAll`, `Buffer`): valid `.xz` Streams with the minimal
  12-byte Block Header, 64 KiB LZMA2 chunks with uncompressed fallback, the
  32-byte zero-Block Stream for empty input, deterministic output, and a
  compression ratio in the `xz -0`..`-3` class. `compress` returns
  `error.BufferRequired` for levels 1-3 (workspaces above the stack budget).
- `lz4.encode.compressBlock` and `lz4.decode.decompressBlock`: raw LZ4 blocks
  over caller-owned buffers, with `lz4.encode.maxCompressedBlockLength` for
  sizing and the decoded length supplied as the decode target's length.
- LZ4 frame format: `lz4.encode.compress`/`compressBuffered` and
  `lz4.decode.decompress`, with XXH32 header, block, and content checksums,
  linked blocks, skippable frames, and `lz4.encode.Level` 2-12 (lz4mid, hash
  chains, and the optimal parser, byte-identical to liblz4 v1.10.0 on
  independent blocks; level 1 is the fast class). Levels 10-12 emit the literal
  token for an input too short to start a match (up to 12 bytes with no
  history) without clearing their encoder tables. `lz4.Writer` and `lz4.Reader`
  stream frames with the named `lz4.Writer.Buffer` and `lz4.Reader.Buffer`.
- `lz4.encode.compressBlockLevel`, `lz4.encode.compressBlockWithHistory`,
  `lz4.decode.decompressBlockBounded`, and
  `lz4.decode.decompressBlockWithHistory` for leveled and linked raw blocks.
- `bzip2.decode.decompress`, `decompressBuffered`, `decompressCounted`, and the
  streaming `bzip2.Reader`: a bzip2 decoder over caller-owned buffers and the
  3,637,440-byte `decode.Buffer`, reading levels 1 through 9 and randomized
  blocks, with a 17-name `DecompressError` and no heap allocation.
- `bzip2.encode` and `bzip2.Writer`: a bzip2 encoder at `encode.Level` 1-9
  (default 9), byte-identical to libbzip2 1.0.8's `bzip2 -<level> -c` and
  Python `bz2.compress` at every level. The one-shot `encode.compress` and
  `encode.compressBuffered` take `encode.Options`, a 7,518,052-byte
  `encode.Buffer`, and `encode.maxCompressedLength`; the streaming `Writer`
  (`Writer.init`, `Writer.writer`, `Writer.finish`, `Writer.streamAll`,
  `Writer.Buffer = encode.Buffer`) produces the same bytes for fed-once input,
  with `flush` never cutting a partial block. No heap allocation; the encoder
  always writes the randomization bit as 0.

### Changed

- `flate.decode.decompress` uses the fast Huffman loop from `flate.Reader` without a separate 64 KiB window.
- Level 1 of `flate`, `gzip`, and `zlib` skips fixed Huffman output for literal runs that force a stored block. The compressed bytes stay the same.
- The CRC-32 kernel behind `gzip` and `xz` uses the aarch64 CRC-32
  instructions or x86 PCLMULQDQ folding when the target has them, keeping
  the slice-by-16 tables elsewhere. The one-shot container decoder copies and
  folds in one pass; gzip decode is 5-11% faster on aarch64 beyond the
  hardware checksum.
- The Adler-32 kernel folds 32-byte u16 lanes and reduces every 704 bytes in
  place of the 16-byte u32 lanes; compressible zlib streams are 15-30% faster
  on the encode and decode paths on aarch64.
- flate levels 6, 7, and 9 compare matches 32 bytes at a step on x86 AVX2;
  aarch64 keeps the faster eight-byte loop.
- `lz4.encode.maxCompressedLength` now returns the one-shot frame bound; the
  raw-block bound moved to `lz4.encode.maxCompressedBlockLength`.
- `zstd.Writer.DefaultBuffer` is now `Buffer(.@"1", 19)` at about 1.5 MiB (was
  2.2 MiB), sized for the level-1 finder tables instead of the level-3
  envelope. `zstd.Dictionary` grows to about 1.3 MiB (1,341,048 bytes) to carry
  level 2's fast and dfast CDict tables for dictionary byte parity at levels
  1-3.

### Fixed

- The zstd Huffman tree builder now reproduces the reference's exact bucket
  sort and quicksort tie order, so equal-count tree descriptions match the
  CLI byte for byte (closing the documented TE11 divergence on inputs such as
  the prose row at level 8 and the `skewlit` sizes). Frames that previously
  differed in the tree description decoded identically; they now also encode
  identically.
- The zstd fast-strategy dictionary attach scan now accepts the frame's first
  position as a match candidate, as the reference does (its virtual index is
  nonzero there), fixing level-1 and level-2 dictionary frames whose source
  repeats its opening bytes. The dfast sequences heuristic uses the strategy's
  `mult = 10 - strategy` (8 at dfast, 9 at fast), fixing its Predefined/FSE
  threshold on dfast frames.

## [0.4.0] - 2026-11-16

### Changed

- The package requires Zig 0.17.0: `minimum_zig_version` is `"0.17.0"`, and
  the 0.16 support and its `nix develop .#zig-old` shell are gone.

## [0.3.0] - 2026-11-10

### Added

- `brotli.decode.decompressBuffered` and `brotli.decode.Buffer`: the
  one-shot decode with its state (about 2.6 MiB, the meta-block tree region)
  in memory the caller places instead of on the stack.
- `brotli.decode.decompressCounted(source, target, buffer)`: the buffered
  one-shot decode, also returning the stream's length in `source`, so a
  caller can find or refuse trailing bytes.
- `flate.encode.Level` gains `@"7"` and `@"9"`: hash chains with lazy match
  evaluation, smaller output than level 6 at lower speed, through `flate`,
  `zlib`, and `gzip`, one-shot and `Writer`.
- `flate.encode.Options.strategy`, and the same field on `zlib.encode.Options`
  and `gzip.encode.Options`: `.filtered` tunes levels 7 and 9 for predictor
  residuals such as PNG's filtered rows.
- `flate.Writer.initInPlace`, `zlib.Writer.initInPlace`, and
  `gzip.Writer.initInPlace` start a stream in existing memory without the copy
  that assigning a new writer makes.

### Changed

- The package builds and tests on Zig 0.17.0 as well as 0.16.0.
  `minimum_zig_version` stays `"0.16.0"`, so a consumer on either version
  resolves the same tree: the version-dependent builtins and type info go
  through a private shim module, and the public API is the same on both.
- aarch64-macos is now in the support tier with x86_64-linux and
  aarch64-linux: a failure on any of the three fails CI. Every other target
  remains best effort.
- `brotli` decodes meta-blocks with up to 256 trees in each category, the
  format's ceiling, where it refused more than 64 with `TooManyTrees`;
  brotli 1.2.0 writes up to 256 literal trees at q4 to q9 on inputs of a
  megabyte. The tree region grows to match: `brotli.Reader.DefaultBuffer`
  is about 18.6 MiB (was 16.7), and `brotli.decode.decompress` keeps about
  2.6 MiB on the stack (was 691 KiB); `decompressBuffered` keeps it off the
  stack. `TooManyTrees` is gone from `DecompressError` and
  `Reader.Error`.
- `flate.Writer.Buffer`, and so `zlib.Writer.Buffer` and
  `gzip.Writer.Buffer`, is a struct holding the window (`window`, the
  former 98,303-byte array) and a block emission's token list and
  compressed-output scratch, 426,636 bytes in all: emitting a block no
  longer takes about 320 KiB of stack, and the writer itself is unchanged.
  Code that indexed the buffer indexes `buffer.window`.
- Short streams compress 2 to 4 times faster: a writer no longer zeroes its
  match-finder tables when it is created, and level 6 no longer clears its
  256-KiB token array for every block.
- `flate.Reader`, and so `zlib.Reader`, `gzip.Reader`, and the zlib and gzip
  one-shot decoders, inflate Huffman blocks 2 to 2.6 times faster: symbols
  decode from a 64-bit bit buffer over the input's buffered bytes, and the
  literal/length table's primary lookup is 10 bits.
- `flate.Reader` inflates a further 1.25 to 1.6 times faster on PNG image
  data, small icon streams included: table entries carry each symbol's
  length or distance base and bit counts, the literal/length table is 11
  bits and builds without a full fill, and up to four literals decode per
  refill.
- `flate.Reader` inflates 4 to 13% faster again on PNG image data: the fast
  loop's bit count and match reach check are cheaper.
- `flate.Reader` and `zlib.Reader` inflate short streams such as TIFF's
  8-KiB Deflate strips 1.05 to 1.39 times faster, and PNG image data 2 to
  33% faster: a block's Huffman tables build without counting and sorting
  symbol by symbol, its header decodes from a bit buffer, and Adler-32 folds
  without multiplies.
- Deflate encodes short streams faster, through `flate`, `zlib`, and `gzip`,
  one-shot and `Writer`: up to 1.28 times at level 1 and 1.08 at levels 6
  and 7 on 8 KiB TIFF strips, from clearing a stream's emitter and each
  Huffman tree's scratch without compiler_rt's byte-wise `memset`.
- `flate.Reader` inflates 2 to 6% faster on photographs' TIFF strips and PNG
  image data, and up to 17% on images with long runs: the fast loop reads its
  input through a cursor.

### Fixed

- Zig packages retain `LICENSE` and `THIRD_PARTY.md` after extraction.
- `zstd.encode` and `zstd.Writer` on big-endian targets took a match's
  length from the wrong end of a vector compare, so frames could decode to
  the wrong bytes (`WrongChecksum`) or differ from the reference encoder's;
  they now write the same frames as on little-endian targets.

## [0.2.0] - 2026-10-31

### Changed

- `flate.encode.Options`, `gzip.encode.Options`, `zlib.encode.Options`, and
  `zstd.encode.Options` require every field: replace `.{}` with `.init` (level
  1, no dictionary) and name every field in a partial literal. Public structs
  that carried field defaults now name a constructor too
  (`brotli.distance.Ring.init`, `brotli.command.State.init`,
  `flate.dynamic.TokenList.empty`, `flate.dynamic.HuffmanEncoder.empty`,
  `gzip.crc32.Checksum.init`, `zlib.adler32.Checksum.init`,
  `zstd.block_compress.State.init`, `zstd.frame.HeaderParser.init`,
  `zstd.xxh64.State.init`, and their peers): construct through those instead
  of a bare `.{}`.

## [0.1.0] - 2026-10-25

### Added

- `compress`: one Zig module with a namespace per codec. The default APIs take
  caller-owned buffers and allocate nothing, and streaming goes through
  `std.Io`.
- `snappy`: block encode and decode, plus a streaming `Writer` and `Reader`
  over Google's framed format: the `sNaPpY` identifier, per-chunk masked
  CRC-32C, and skippable chunks.
- `flate` (RFC 1951): raw DEFLATE both directions, levels 1 and 6, named by
  the zlib scale in a `Level` enum.
- `gzip` (RFC 1952) and `zlib` (RFC 1950): both directions over `flate`, with
  the container checksum verified on decode and a preset dictionary option.
- `zstd` (RFC 8878): decode with the frame checksum and content size verified,
  levels 1 and 3 byte-identical to the reference CLI in a `Level` enum,
  dictionaries through `zstd.Dictionary.parse` and `zstd.Dictionary.initRaw`,
  and streaming.
- `brotli` (RFC 7932): the complete decoder, including the static dictionary,
  and an encoder at quality 3, both one-shot and streaming.
- `examples/`: one command-line tool per codec, compiled and exercised by
  `just test`.
