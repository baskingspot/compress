# xz / LZMA research notes

The research stage of the codec development loop for adding xz/LZMA to
`compress`: the `.xz` container (`docs/specs/xz-file-format.txt`, version 1.2.1),
its LZMA2 filter, the LZMA1 core, and the legacy `.lzma` format
(`docs/specs/lzma-specification.txt`, LZMA SDK draft 2015-06-14). Every
requirement line cites the vendored file and section; the two reference-only
wire areas (the LZMA2 chunk header and LZMA2 reset rules) are not in either
vendored spec and cite liblzma 5.8.4 source explicitly, never silently. Where
the spec, the reference implementation, and the Go/Zig implementations disagree,
both sides are recorded as a decision for the parent.

## 0. Provenance

### 0.1 Vendored specs

- **`docs/specs/xz-file-format.txt`** — `.xz` File Format, Version 1.2.1
  (2024-04-08), title line `.xz File Format`, **44,512 bytes, 1,174 lines**,
  SHA-256 `acc324b995261e6d9d5793c6a504639a6dfe97f2ccaf3cf8667f20a2486fc85b`.
  Fetched 2026-12-20 from `https://tukaani.org/xz/xz-file-format.txt`
  (`last-modified: Mon, 08 Apr 2024 15:07:34 GMT`, `content-length: 44512`),
  byte-identical to `doc/xz-file-format.txt` in the xz 5.8.4 release tarball.
  Both the document's own §0.1 ("This document has been put into the public
  domain") and xz 5.8.4 `COPYING` ("The files xz-file-format.txt and
  lzma-file-format.xt are in the public domain but may be distributed under
  the terms of 0BSD too") permit verbatim redistribution. No edits.
  Provenance row for `docs/specs/README.md`:
  `| xz-file-format.txt | https://tukaani.org/xz/xz-file-format.txt | 2026-12-20 |`
- **`docs/specs/lzma-specification.txt`** — "LZMA specification (DRAFT
  version)", Author Igor Pavlov, Date 2015-06-14, **36,761 bytes, 1,176
  lines**, SHA-256 `6a4d441c2fa1d8d37b0189c7147a4b5424d5cdb122a7fc1fbebd022864ed54fb`.
  The task URL `https://tukaani.org/xz/lzma-specification.txt` returns **HTTP
  404** (checked 2026-12-20, header only; the xz site does not host an LZMA
  specification under that path). The canonical source is the official LZMA
  SDK page, `https://www.7-zip.org/sdk.html`, which links the 12 KB
  2015-06-14 "LZMA Specification" at
  `https://www.7-zip.org/a/lzma-specification.7z` (12,888 bytes, SHA-256
  `4529aca392d6b9598f72086e7d136b1e05d2863bf7a757836d3fd4f49e623b58`).
  Extracting that archive with `uvx --from py7zr` yields
  `lzma-specification.txt` with the SHA-256 above; it is byte-identical to the
  `DOC/lzma-specification.txt` in the official LZMA SDK 26.06 archive
  (`lzma2606.7z`, 1,784,871 bytes, SHA-256
  `1d9da340870b12712e9068be178a4436fbad785486b62aed6e2aa88ea1e3bb65`) and to
  the `jljusten/LZMA-SDK` master mirror raw file. License: the LZMA SDK is
  placed in the public domain by Igor Pavlov (`DOC/lzma-sdk.txt`: "LZMA SDK is
  written and placed in the public domain by Igor Pavlov ... Anyone is free to
  copy, modify, publish, use, compile, sell, or distribute the original LZMA
  SDK code ..."); the 7-zip SDK page states the same. The specification text
  itself carries no per-file license block, so the SDK's public-domain notice
  is the license of record; verbatim redistribution is permitted. No edits.
  Provenance row for `docs/specs/README.md`:
  `| lzma-specification.txt | https://www.7-zip.org/a/lzma-specification.7z (extracted DOC/lzma-specification.txt; https://tukaani.org/xz/lzma-specification.txt returned 404) | 2026-12-20 |`
- Also read for this file, **not vendored** (the task limits docs/specs writes
  to the two files above): xz 5.8.4 `doc/lzma-file-format.txt` (6,090 bytes,
  public domain, "The .lzma File Format", last modified 2024-04-08), which
  documents the `.lzma` header and the XZ Utils `lc+lp`/256 GiB restrictions
  used in the divergence rows below.

### 0.2 Reference implementations and oracles

- **liblzma / xz 5.8.4** — box CLI `xz (XZ Utils) 5.8.4`, `liblzma 5.8.4`,
  `/nix/store/bwx9adyb1wnx5k4ir50jna7f86nk20xc-xz-5.8.4-bin/bin/xz`; source
  tarball fetched 2026-12-20 from the GitHub v5.8.4 release,
  `xz-5.8.4.tar.xz` 1,567,192 bytes, SHA-256
  `4ce24038fd4221e0d13bc1a2de7a4db56e90b92b3bf75321f6c14be73f65de4b`,
  extracted to `/tmp/xz-research-src/xz-5.8.4`. License: liblzma and the CLI
  are 0BSD; `tests/files/` and its README are 0BSD per `COPYING` and the
  README header (see §6). **5.8.4 caveat**: GHSA-vhhh-g38j-pr8q, published
  2026-12-03, *LZMA2 encoder data corruption*: "In XZ Utils 5.8.4 and older,
  the LZMA2 encoder can corrupt data ... With dictionary sizes smaller than
  64 KiB, triggering the bug might also result in invalid memory reads. The
  bug has been fixed in XZ Utils 5.8.5" (release note: "Creating a test file
  to trigger this bug isn't straightforward, and at the time of this release,
  no such files are known"). The decoder is not named. `nixpkgs#xz.version`
  evaluates to `"5.8.4"` on this box today; v5.8.5 was released 2026-12-03.
  See OQ10 for the oracle-pin decision.
- **Python 3.14.10 `lzma` module** — stdlib, PSF license; `_lzma.so` links
  `/nix/store/hvhbz92gzbv1h3qq0pmjm82w81yvvrfp-xz-5.8.4/lib/liblzma.so.5`
  (same 5.8.4, different store path from the CLI). `lzma.decompress` is not a
  multi-stream/padding conformance oracle: its Python loop catches `LZMAError`
  from a later stream when `results` is non-empty and silently breaks, while
  raising `Compressed data ended...` when the leftover stream is all zeros
  (see §1.1 probes and T7).
- **LZMA SDK 2015 specification archive + LZMA SDK 26.06** — public domain,
  official 7-zip downloads (hashes in §0.1). The 2015 archive includes
  `LzmaSpec.cpp` (unoptimized C++ reference decoder, 15,997 bytes) and
  `examples/` (seven `.lzma` fixtures, §6.2).
- **Zig 0.17.1 std** (MIT; `zig env` → `/nix/store/5hhlg5dv4xqlm4ksvfjbqlmflvqa36bi-zig-0.17.1/lib/std`):
  `std/compress/xz.zig` (5 lines, just re-exports `xz/Decompress.zig`),
  `std/compress/xz/Decompress.zig` (319 lines), `std/compress/lzma.zig`
  (760 lines), `std/compress/lzma2.zig` (282 lines). Decode-only and
  allocator-based; quality audit in §5.3.
- **Go `ulikunitz/xz`** — master commit
  `b261d48f4cca530f71d395e51e33cb73688bb690` (2026-11-29), latest stable tag
  `v0.5.18`, newest tags `v2.0.0-dev.4` / `v2.0.0-dev.3` (pre-release; no v1
  tag and no stable v2 tag);
  **BSD-3-Clause** (`LICENSE` verified: redistribution/source/binary notice
  plus no-endorsement clause, Copyright 2014-2022 Ulrich Kunitz). Shallow
  clone to `/tmp/xz-research-src/ulikunitz-xz`. Its Go package doc still says
  "supports version 1.0.4 ... without the non-LZMA2 filters"; the reader has
  `ReaderConfig.DictCap` (default 128 MiB) and `SingleStream`, and the `lzma`
  subpackage has LZMA1/LZMA2 reader/writer code. Fixture inventory §6.3.
- **No xz/LZMA in klauspost/compress or Go std**: verified local
  `~/code/klauspost-compress` (commit
  `8df4d013ff17ae31f0e013c4e56759037ff775e6`: directories are compressible,
  dict, flate, fse, gzip, gzhttp, huff0, internal, s2, snappy, testdata, zip,
  zlib, zstd — no xz/lzma) and local Go std (`~/code/golang/go/src/compress`:
  bzip2, flate, gzip, lzw, testdata, zlib). Go's only xz/LZMA reference in
  this set is `ulikunitz/xz` (and the LZMA SDK's Go port).
- **Probes** — all commands below were run in `/tmp/xz-research-probe` and
  `/tmp/xz-research-src` on 2026-12-20: `xz --version`, `xz --long-help`,
  `xz` encode/decode at presets 0-9 and checks none/crc32/crc64/sha256,
  `python3 -c` `lzma` FORMAT_XZ/FORMAT_ALONE/FORMAT_RAW probes (dictionary
  sizes, lc/lp/pb ranges, chunk control bytes), `xz -dc` over the full
  `tests/files` good/bad/unsupported set, `zig run` probes for
  `std.hash.crc.@"CRC-32/ISO-HDLC"`, `@"CRC-64/XZ"`, `Sha256`, and
  `std.compress.xz.Decompress`. Scratch trees are deleted before finishing.

### 0.3 Premise corrections (recorded, not smoothed over)

1. **The LZMA specification URL in the brief is dead.** `tukaani.org/xz/lzma-specification.txt`
   returns 404; the canonical document is the public-domain LZMA SDK
   `lzma-specification.txt` (2015-06-14). Both the xz source's
   `doc/lzma-file-format.txt` and the LZMA SDK spec were read; only the
   latter is vendored as `docs/specs/lzma-specification.txt` per the task's
   file list.
2. **The dictionary-size range is 4 KiB .. 4 GiB - 1, not 4 KiB .. 64 MiB.**
   `xz-file-format.txt §5.3.1`: "The smallest dictionary size is 4 KiB and
   the biggest is 4 GiB", encoded by raw values 0..40; raw value 40 is
   `UINT32_MAX` (4,294,967,295 bytes). Presets use 256 KiB (-0) through
   64 MiB (-9); the xz CLI encoder caps `--lzma2=dict` at 1536 MiB
   (`xz --long-help`: "4KiB - 1536MiB"); liblzma's encoder rejects
   `dict_size` values outside [4096, ...] and rounds non-representable values
   up to the next representable LZMA2 code. A 64 MiB cap is a library buffer
   policy, not the format's limit.
3. **The LZMA2 chunk wire format is not in either vendored spec.**
   `xz-file-format.txt §3.2` says the filter-specific data format is "out of
   scope of this document"; `§5.3.1` defines only the filter ID and the
   one-byte dictionary-size property. `lzma-specification.txt` describes the
   LZMA1 algorithm, the `.lzma` header, and the "new scheme" dictionary code
   and `lc+lp <= 4` rule, but not the LZMA2 chunk headers. The authority used
   here is liblzma 5.8.4 `src/liblzma/lzma/lzma2_decoder.c` /
   `lzma2_encoder.c` (0BSD), corroborated by xz 5.8.4 `tests/files` and by
   decoded probes. Tests must cite those paths/sections honestly; see OQ8.
4. **`std.compress.xz` is not a usable conformance oracle.** It is
   decode-only, allocator-based, and incomplete: checksum verification is
   `// TODO` and ignored; `discard` is `@panic("TODO")`; block filter
   properties are read as one byte and ignored (`_ = try input.takeByte()`);
   the block dictionary size is never enforced (LZMA2 output is staged in a
   growable `AccumBuffer` with `memlimit = maxInt(usize)`); only one stream is
   decoded and trailing input is ignored; `ReadFailed`/`ReadVec` ignore the
   caller's buffers. Empirically, a byte flipped in `hello-crc64.xz`'s CRC64
   Check field decoded with `OK read=13 ... err=null`, while a footer CRC flip
   gave `WrongChecksum`; concatenated streams returned only the first 13
   bytes; trailing 1 zero byte and `XXXX` both decoded cleanly. See §5.3.
5. **`docs/slop/plan.md` lists xz/lzma under non-goals** ("Non-goals until
   the core codec set ships ... xz/lzma (std.compress already ships those)").
   This research is the add-xz request; the parent should update the plan's
   scope/non-goal line if this proceeds (the std premise is now known to be
   a partial, unverified decoder).
6. **xz 5.8.4 carries a known LZMA2 *encoder* bug** (GHSA-vhhh-g38j-pr8q,
   fixed in 5.8.5, released 2026-12-03); see OQ10.

## 1. Format summary

### 1.1 `.xz` container (`xz-file-format.txt`)

**Conventions** (`§1.1`, `§1.2`): bytes are 8 bits; null byte is 0x00.
Fixed-size multibyte integers (CRC32, Backward Size) are little-endian.
Sizes and counts use a variable-length integer (VLI): 7 bits per byte,
little-endian groups, high bit set on every byte but the last; values are
limited to 63 bits, max 9 bytes. The spec's `decode()` C code (`§1.2`) rejects
a non-minimal encoding (a multi-byte VLI whose last byte is `0x00`) and any
encoding longer than 9 bytes.

**Overall structure** (`§2`): a standalone `.xz` file is one or more
**Streams**, with optional **Stream Padding** between or after them. Stream
and Stream Padding sizes are multiples of four bytes, so "the size of every
valid .xz file MUST be a multiple of four bytes" (`§2`). A decoder handling
standalone files "SHOULD support files that have more than one Stream or
Stream Padding"; when `.xz` is embedded in another format it usually stops
after the first Stream (`§2`). A 0-byte input is therefore not a valid
standalone `.xz` file (the xz CLI says `File format not recognized`; Python
raises `Compressed data ended before the end-of-stream marker was reached`).

**Stream** (`§2.1`): Stream Header (12 bytes) → zero or more Blocks → Index
→ Stream Footer (12 bytes). Every field's size is a multiple of four. The
Index is at most 16 GiB (2^34); the block count is limited only by that.
Total Stream size and total uncompressed data per Stream MUST each be less
than 8 EiB (2^63 bytes); a multi-stream decoder MAY apply those limits to the
whole file instead (`§2.1`).

**Stream Header** (`§2.1.1`, 12 bytes):

| bytes | field | rule |
|---|---|---|
| 0-5 | Header Magic Bytes | `FD 37 7A 58 5A 00` (`§2.1.1.1`); mismatch MUST error. `0xFD` chosen so `.lzma` detection (first byte 0x00..0xE0) cannot collide |
| 6-7 | Stream Flags | byte 6 "is always a null byte"; byte 7: bits 0-3 Check ID, bits 4-7 "Reserved for future use; MUST be zero for now" (`§2.1.1.2`). Any reserved bit set MUST error |
| 8-11 | CRC32 | u32 LE over the 2-byte Stream Flags (`§2.1.1.3`); mismatch MUST error |

Check IDs (`§2.1.1.2` table): `0x00` None (0 bytes), `0x01` CRC32 (4),
`0x04` CRC64 (8), `0x0A` SHA-256 (32); all others are Reserved (sizes 4, 8,
16, or 32 by ID); implementations SHOULD support at least None and CRC32 and
"Supporting other Check IDs is OPTIONAL. If an unsupported Check is used, the
decoder SHOULD indicate a warning or error" (`§2.1.1.2`). liblzma
`stream_flags_decoder.c` additionally rejects a nonzero first Stream Flags
byte and high nibble (`in[0] != 0x00 || (in[1] & 0xF0)` → `LZMA_OPTIONS_ERROR`).

**Stream Footer** (`§2.1.2`, 12 bytes):

| bytes | field | rule |
|---|---|---|
| 0-3 | CRC32 | u32 LE over Backward Size + Stream Flags (the following 6 bytes); mismatch MUST error (`§2.1.2.1`) |
| 4-7 | Backward Size | u32 LE; `real_backward_size = (stored + 1) * 4`; MUST match the real Index size or error (`§2.1.2.2`) |
| 8-9 | Stream Flags | "a copy of the Stream Flags field from the Stream Header"; decoder MUST compare and error if not identical (`§2.1.2.3`) |
| 10-11 | Footer Magic Bytes | `59 5A` (`"YZ"`); the decoder MUST verify as the last step and error on mismatch (`§2.1.2.4`) |

**Block** (`§3`): Block Header → Compressed Data → Block Padding → Check.

- **Block Header** (`§3.1`): first byte **Block Header Size** in `[0x01,
  0xFF]`, `(byte + 1) * 4` bytes total, minimum 8, maximum 1024; `0x00`
  overlaps the Index Indicator (`§3.1.1`, `§4.1`). Then **Block Flags**
  (`§3.1.2`): bits 0-1 encode number of filters minus one (1..4), bits 2-5
  reserved and MUST be zero (decoder MUST error if set), bit 6 Compressed Size
  present, bit 7 Uncompressed Size present. Optional **Compressed Size** and
  **Uncompressed Size** are VLIs; Compressed Size "MUST be non-zero"; each
  MUST match the real value or error (`§3.1.3`, `§3.1.4`; the spec notes the
  only reliable uncompressed size is obtained by uncompressing). **List of
  Filter Flags** (`§3.1.5`): per filter, Filter ID VLI, Size of Properties
  VLI, then that many property bytes; Filter IDs `>= 2^62` are reserved for
  internal use and "MUST never be used in List of Filter Flags". **Header
  Padding** is zero bytes up to the declared header size; any nonzero byte
  MUST error (`§3.1.6`). **CRC32** is u32 LE over the header excluding the
  CRC32 field; mismatch MUST error (`§3.1.7`); validating it before parsing
  distinguishes corrupt files from unsupported ones (liblzma does this first).
- **Compressed Data** (`§3.2`): format defined by the filter chain; out of
  scope of the spec except §5.3's simple filters.
- **Block Padding** (`§3.3`): 0-3 null bytes to make the Block size a
  multiple of four; any nonzero byte MUST error. Since the header is a
  multiple of four and every defined Check size is a multiple of four,
  padding depends on header + compressed data only.
- **Check** (`§3.4`): type and size from the Stream Flags; calculated over
  the original uncompressed data of that Block; mismatch MUST error; an
  unsupported Check type SHOULD warn or error. CRC32 is the ISO 3309
  reflected 0xEDB88320 CRC-32 (same as gzip); CRC64 uses reflected
  polynomial `0xC96C5795D7870F42` with initial/final complement; both are
  pinned by the spec's own C sample (`§6`). Stored little-endian; SHA-256 is
  the 32-byte digest in standard order. The xz CLI's default check is CRC64
  (`xz --long-help`: "crc64 (default)"); Python `lzma.compress` also defaults
  to CRC64.

**Index** (`§4`): `0x00` Index Indicator → Number of Records VLI → List of
Records (each: Unpadded Size VLI, Uncompressed Size VLI) → Index Padding
(0-3 null bytes to a multiple of four; nonzero MUST error, `§4.4`) → CRC32
u32 LE over everything before it (`§4.5`; mismatch MUST error). Number of
Records MUST equal the real number of Blocks (`§4.2`); after all Blocks are
decoded the decoder MUST verify each Record's Unpadded Size and Uncompressed
Size match the real Block values (`§4.3`). For partial/random-access decoding
the processed sizes MUST not exceed the stored sizes (`§4.3`). Unpadded Size
= Block Header + Compressed Data + Check (excludes Block Padding); it MUST
never be zero and its minimum is five (`§4.3.1`). The spec's implementation
hint for constant memory is to hash both the real size values and the List of
Records and compare (`§4.3`); liblzma's `index_hash.c` does exactly that
(SHA-256 over the two 64-bit sizes, plus totals/count checks).

**Filter chains** (`§5`): when multiple filters are present, encoder applies
Filter 0, 1, ... n and decoder applies them in reverse (last filter first,
`§5`). At most four filters; at most three non-last filters, and only two of
the non-last filters may change data size; non-last size-changing filters
must bound decompression expansion (`§5.2`). The last filter (LZMA2 in our
scope) may be a size-changing compression filter.

- **LZMA2** (`§5.3.1`): Filter ID `0x21`, Size of Properties `1` byte,
  changes size Yes, **not allowed as a non-last filter**, allowed as last
  filter. Property byte: bits 0-5 Dictionary Size code, bits 6-7 reserved and
  "MUST be zero for now"; code > 40 is invalid (`DICTIONARY_TOO_BIG`).
  `dict = code == 40 ? 0xFFFFFFFF : ((2 | (code & 1)) << (code / 2 + 11))`:
  code 0 = 4 KiB, 1 = 6 KiB, 2 = 8 KiB, ..., 39 = 3072 MiB, 40 = 4096 MiB -
  1 B. `xz-file-format.txt §5.3.1` is the citation for the filter property;
  the chunk stream that follows is §1.2 below.
- **BCJ filters** (`§5.3.2`): Filter IDs `0x04` x86, `0x05` PowerPC, `0x06`
  IA64, `0x07` ARM, `0x08` ARM Thumb, `0x09` SPARC, `0x0A` ARM64, `0x0B`
  RISC-V; properties size 0 or 4 bytes (start offset, alignment-checked);
  non-last only, never last. **Delta** (`§5.3.3`): Filter ID `0x03`,
  properties 1 byte distance-1, non-last only, never last. **Scope:** this
  package's plan is LZMA2 only; any block whose filter list is not exactly
  one LZMA2 filter is refused (`UnsupportedFilter`) — BCJ/Delta are listed as
  refused, not implemented. Custom filter IDs (`§5.4`) are out of scope.

**Stream Padding** (`§2.2`): only decoders supporting concatenated Streams
MUST support padding; it MUST be null bytes, its size MUST be a multiple of
four, empty padding is allowed, and violations MUST error. Non-empty padding
at the end of the file is allowed; backward parsers must account for it.

**Verified wire bytes** (xz 5.8.4 CLI and Python 3.14.10 `lzma` agree byte for
byte):

- Empty stream (zero blocks), 32 bytes for every check:
  - none: `fd377a585a000000ff12d941` (header) `000000001cdf4421` (index:
    `00` indicator, `00` records, `0000` padding, `1cdf4421` CRC32)
    `06729e7a010000000000595a` (footer: CRC32 `06729e7a`, backward size
    `01000000`, flags `0000`, magic `595a`).
  - crc32: flags `0001`, header CRC `6922de36`, footer `...9042990d010000000001595a`.
  - crc64: flags `0004`, header CRC `e6d6b446`, footer `...1fb6f37d010000000004595a`.
  - sha256: flags `000a`, header CRC `e1fb0ca1`, footer `...189b4b9a01000000000a595a`.
- `"Hello\nWorld!\n"` (13 bytes) with xz CLI `-6` (dict 8 MiB, props code
  22 = `0x16`, block header with both sizes = 20 bytes, LZMA2 uncompressed
  chunk `01 00 0c <13 bytes> 00`, block padding 3 zeros):
  - none 72 bytes, crc32 76, crc64 80, sha256 104; check bytes:
    crc32 `43a3a215`, crc64 `ef2e88119d3f96ca`, sha256
    `8e5935e7e13368cd9688fe8f48a0955293676a021562582c7e848dafe13fb046`.
  - Index record: unpadded size = 20 + 17 + check_size (37/41/45/69),
    uncompressed 13; Backward Size = 8 (`01 00 00 00`); footer flags match
    header.
- xz CLI presets 0..9 block filter property bytes: `0c` (256 KiB), `10`
  (1 MiB), `12` (2 MiB), `14` (4 MiB), `14` (4 MiB), `16` (8 MiB), `16`
  (8 MiB), `18` (16 MiB), `1a` (32 MiB), `1c` (64 MiB). Matches liblzma
  `lzma_encoder_presets.c` `dict_pow2 = {18,20,21,22,22,23,23,24,25,26}`.
- Python `lzma.compress(..., format=FORMAT_XZ)` writes a 12-byte block header
  with flags `0x00` (no Compressed/Uncompressed Size fields); xz CLI on our
  file input writes a 20-byte block header with flags `0xc0` (both fields).
  Both are legal; the fields are optional (`§3.1.2`-`§3.1.4`).

### 1.2 LZMA2 chunk format (liblzma wire authority; not in the vendored specs)

The LZMA2 filter property supplies only the dictionary size (§5.3.1). The
Compressed Data of an LZMA2 block is a sequence of chunks ending with a
`0x00` end-of-payload marker. From liblzma 5.8.4
`src/liblzma/lzma/lzma2_decoder.c` (`SEQ_CONTROL` etc.) and
`lzma2_encoder.c` (`lzma2_header_lzma`, `lzma2_header_uncompressed`), with
all values verified by decoding probes:

| first byte `control` | chunk kind | following bytes |
|---|---|---|
| `0x00` | end-of-payload marker | none; ends the LZMA2 stream (an empty LZMA2 stream is the single byte `00`) |
| `0x01` | uncompressed chunk, **dictionary reset** | 2 bytes big-endian `(uncompressed_size - 1)`, then that many raw bytes |
| `0x02` | uncompressed chunk, no reset | same |
| `0x03..0x7F` | invalid / reserved | decoder error (`bad-1-lzma2-6.xz` tests `0x03`) |
| `0x80..0xFF` | LZMA chunk | see below |

For an LZMA chunk (`control & 0x80 != 0`):

- `uncompressed_size - 1` is 21 bits: the high 5 bits are `control & 0x1F`,
  then 2 bytes big-endian hold bits 0..15. Range 1 .. 2,097,152 (2 MiB).
- `compressed_size - 1` is 2 bytes big-endian. Range 1 .. 65,536 (64 KiB).
- Reset mode = `(control >> 5) & 3`:
  - `0` (controls `0x80..0x9F`): no reset; continue LZMA state, probabilities,
    dictionary, and properties from the previous chunk.
  - `1` (`0xA0..0xBF`): state reset (probabilities, state machine, rep
    distances, `LenDecoder`/`RepLenDecoder`/distance coders reset); dictionary
    and properties retained; no properties byte follows.
  - `2` (`0xC0..0xDF`): state reset + new properties byte
    `(pb*5 + lp)*9 + lc`.
  - `3` (`0xE0..0xFF`): dictionary reset + state reset + new properties byte.
- The properties byte follows only for modes 2 and 3. It must decode to
  `lc <= 4`, `lp <= 4`, `lc + lp <= 4`, `pb <= 4` (liblzma
  `lzma_lzma_lclppb_decode` and `is_lclppb_valid` reject `lc+lp > 4`, so
  `bad-1-lzma2-3.xz`'s `lc=8,lp=0,pb=0` fails).
- Then `compressed_size` bytes of range-coded LZMA1 data (range-coder 5-byte
  init included; no LZMA end-of-payload marker inside an LZMA2 chunk —
  `bad-1-lzma2-7.xz` is an LZMA-level EOPM and must be rejected). The chunk's
  uncompressed size is exact; liblzma's decoder requires the range coder to
  be at `code == 0` when the last chunk byte is consumed and requires 0
  compressed bytes left over (`bad-1-lzma2-9/10/11.xz`).
- Decoder reset state machine (`lzma2_decoder.c`): initially
  `need_properties = true` and `need_dictionary_reset = true` (no preset
  dict). A control `>= 0xE0` or `control == 1` sets both `need_properties`
  and `need_dictionary_reset`; any other control while
  `need_dictionary_reset` is true is an error (`bad-1-lzma2-1.xz`: first
  uncompressed chunk without dictionary reset). A chunk with
  `control >= 0xC0` supplies properties and clears `need_properties`;
  `control >= 0xA0` resets state; a control `0x80..0xBF` while
  `need_properties` is true is an error (`bad-1-lzma2-4/5/8.xz`). A control
  `0x01` after a previous LZMA chunk resets the dictionary and forces the
  next LZMA chunk to carry properties (`good-1-lzma2-4.xz` is mode 3 →
  uncompressed `01` → mode 2 with props `5d`).
- Uncompressed chunks append raw bytes to the dictionary; they do not reset
  the LZMA probability/state unless the control is `0x01` (dictionary reset)
  or the encoder chooses a later state-reset chunk. liblzma's encoder falls
  back to an uncompressed chunk when `compressed_size >= uncompressed_size`
  and sets `need_state_reset = true` afterwards (`lzma2_encoder.c`).

Probe results (Python `lzma.LZMACompressor(format=FORMAT_RAW,
filters=[{"id": FILTER_LZMA2, dict_size: 4096}])`):

- empty stream: `00`.
- 1000 incompressible bytes: `01 03 e7 <1000 bytes> 00` (control 1, size
  0x03e7+1 = 1000, raw bytes, end marker).
- `"abcabcabcabcabcabc"` (18 bytes, dict 4 KiB, lc=3,lp=0,pb=2): `e0 00 11
  00 08 5d 00 30 98 88 aa 02 07 d0 00 00` — control `e0` (dict reset + state
  reset + props), usz-1 `00 11` = 17 → 18, csz-1 `00 08` = 8 → 9, props `5d`
  (lc=3 lp=0 pb=2), 9 bytes range code (`00 30 98 88 aa 02 07 d0 00`), end
  `00`.
- 2.8 MB repetitive input with dict 4096: first chunk `ff ff 1d 01 7a 5d ...`
  (control `ff` = mode 3; usz-1 has high 5 bits `0x1f`, low bytes `ff 1d`,
  so usz = `(0x1f << 16) + 0xff1d + 1` = 2,096,926; csz-1 bytes `01 7a`
  give csz = 379; props `5d`), then `87 ...` (mode 0 no reset, continuing
  state/props), then `00`.
- The xz 5.8.4 fixtures confirm all reset modes: `good-1-lzma2-1.xz` has
  `e0 ... prop=5d` then `c0 ... prop=0b` (lc=2 lp=1 pb=0); `good-1-lzma2-2`
  has `e0 ... 5d` then `a0` (state reset, no props); `good-1-lzma2-3` has
  uncompressed `01` (dict reset) then `c0 ... 5d`; `good-1-lzma2-4` has
  `e0 ... 5d`, uncompressed `01`, then `c0 ... 5d`; `good-1-lzma2-5` has
  just `00` (empty LZMA2 stream in a block with 0 uncompressed bytes).

### 1.3 LZMA1 core and `.lzma` format (`lzma-specification.txt`)

**`.lzma` header** (`lzma-specification.txt §"lzma file format"`): 13 bytes —
1 byte Properties `(pb * 5 + lp) * 9 + lc`, 4 bytes Dictionary Size LE, 8
bytes Uncompressed Size LE, then LZMA compressed data. Property ranges:
`lc [0,8]`, `lp [0,4]`, `pb [0,4]`, `dictSize [0, 2^32-1]`. A props byte
`>= 9*5*5` (225) is invalid. Dictionary size below `1 << 12` (4096) MUST be
raised to 4096 by the decoder (`§"lzma file format"`). Uncompressed Size all
ones (`0xFFFF_FFFF_FFFF_FFFF`) means unknown and an End of Payload Marker is
present; if known, decoding MUST finish after that many bytes, and if an EOPM
is present the decoder must read it too. `doc/lzma-file-format.txt` (XZ
Utils) adds: XZ Utils rejects known sizes >= 256 GiB (2^38) as a heuristic;
XZ Utils requires `lc + lp <= 4` (the `doc` states this; liblzma's code
actually also rejects `lc > 4` — see T4).

**Sliding window** (`§"Sliding Window"`): the stream decodes a sequence of
LITERALs (one byte) and MATCHes (distance-length). A match distance "can not
be larger than dictionary size" and "can not be larger than the number of
bytes in the uncompressed stream that were decoded before that match"; a
match copies byte-by-byte, so overlapping matches repeat the pattern. The
spec gives a cyclic `COutWindow` with `TotalPos`, `Pos`, `Size`, `IsFull`.

**Range decoder** (`§"Range Decoder"`): reads 5 initial bytes: first byte must
be `0x00` or the decoder must stop and report error; next four bytes are the
big-endian `Code`; `Range = 0xFFFFFFFF`. If `b != 0 || Code == Range`, the
`Corrupted` flag is set; "The reference LZMA Decoder ignores the value of the
`Corrupted` variable ... another LZMA Decoder implementations must also ignore
the value of the `Corrupted` variable"; the encoder is required to produce
streams that never set it. Normalization: when `Range < (1 << 24)`, shift
`Range <<= 8` and `Code = (Code << 8) | next_byte` (low 32 bits). Direct bits
(`DecodeDirectBits`): `Range >>= 1; Code -= Range; t = 0 - (Code >> 31);
Code += Range & t; if (Code == Range) Corrupted = true; Normalize(); res =
(res << 1) + t + 1`. At end, `IsFinishedOK()` is `Code == 0`.

**Probability model** (`§"The Bit Decoding with Probability Model"`): 11-bit
probability of symbol 0, stored in 16-bit counters, initialized to
`(1 << 11) / 2 = 0x400`. `DecodeBit`: `bound = (Range >> 11) * prob`; if
`Code < bound`: `prob += (2048 - prob) >> 5`, `Range = bound`, symbol 0; else
`prob -= prob >> 5`, `Code -= bound`, `Range -= bound`, symbol 1; then
`Normalize()`. Binary trees (`§"The Binary Tree of bit model counters"`):
normal tree decodes MSB-first (`m = (m << 1) + bit`, result `m - (1 <<
n)`); reverse tree decodes LSB-first via `BitTreeReverseDecode` (`symbol |=
bit << i`). The code's `CBitTreeDecoder<NumBits>` allocates `1 << NumBits` counters and
indexes 1..(1 << NumBits) - 1 (index 0 unused); the section's prose says
`2 << NumBits` counters and `(2 << NumBits) - 1` used, which is a factor-of-two
prose slip against its own C code. Follow the code (and liblzma): `1 << n`
counters.

**Literal decoder** (`§"The Literal Decoding"`): `1 << (lc + lp)` tables of
`0x300` probabilities each. Table index:
`((TotalPos & ((1 << lp) - 1)) << lc) + (prevByte >> (8 - lc))`, where
`prevByte` is the last output byte or 0 when the window is empty. If the
previous state was non-literal (`state >= 7`; the prose says "State > 7" but
the spec's own C uses `if (state >= 7)` and liblzma uses `state < 7` as
literal states — see T4a), the first bits use the matched-literal path with
`matchByte` = byte at distance `rep0 + 1`: bit tree indexes
`((1 + matchBit) << 8) + symbol`; once the decoded bit differs from the match
bit it falls through to the normal `probs[symbol]` path. Tree starts at
`symbol = 1`, shifts left + bit until `symbol >= 0x100`; output `symbol -
0x100`.

**Match length** (`§"The match length decoding"`): `LenDecoder` and
`RepLenDecoder`, each with `Choice`, `Choice2`, `LowCoder[posState]` (3-bit
normal tree, 16 slots, value 0..7), `MidCoder[posState]` (3-bit, +8),
`HighCoder` (8-bit, +16). Decoded zero-based length 0..271; real length =
`len + 2` (2..273). `posState = TotalPos & ((1 << pb) - 1)`.

**Distance decoder** (`§"The match distance decoding"`): `lenState = min(len,
3)` where `len` is the zero-based match length. `PosSlotDecoder[lenState]`
is a 6-bit normal tree (posSlot 0..63). `posSlot < 4` → zero-based distance
= posSlot. Otherwise `numDirectBits = (posSlot >> 1) - 1` and
`dist = (2 | (posSlot & 1)) << numDirectBits`. For `4 <= posSlot < 14`,
add `BitTreeReverseDecode(PosDecoders + dist - posSlot, numDirectBits)`
(`PosDecoders` has 115 entries). For `posSlot >= 14`, add
`DecodeDirectBits(numDirectBits - 4) << 4` plus `AlignDecoder` (4-bit reverse
tree). Real match distance = `dist + 1`. Zero-based `dist == 0xFFFFFFFF`
(`2^32` actual distance) is the End-of-Stream marker; real match distances
are at most `2^32 - 1`. Dictionaries can be up to `4 GiB - 1`; a match must
satisfy `rep0 < dictSize` and be within the already-decoded output.

**States, reps, flow** (`§"The main loop of decoder"`, `§"Simple Match"`,
`§"Rep Match"`): 12 states 0..11, `state` starts 0; `rep0..rep3` start 0.
`posState = TotalPos & ((1 << pb) - 1)`, `state2 = (state << 4) + posState`
(`kNumPosBitsMax = 4` regardless of `pb`; only `posState <= 2^pb - 1` is
used). The position contexts (`posState`, literal `lp` bits) use the total
decoded position (`TotalPos`), not the ring cursor; use a u64 output count so
LZMA1's arbitrary dictionary sizes cannot alias the low bits (LZMA2's 41
sizes are all multiples of 2048 and would mask identically, but the count is
the spec quantity). `IsMatch[state2]` 0 = literal, 1 = match; then `IsRep[state]` 0 =
Simple Match, 1 = Rep Match; then `IsRepG0[state]`: 0 = rep0, and
`IsRep0Long[state2]` 0 = Short Rep Match (one byte at rep0+1), 1 = Rep Match
0; 1 = `IsRepG1` → rep1 or `IsRepG2` → rep2/rep3. The state updates are:
`Literal`: `state < 4 ? 0 : state < 10 ? state - 3 : state - 6`;
`Match`: `state < 7 ? 7 : 10`; `Rep`: `state < 7 ? 8 : 11`; `ShortRep`:
`state < 7 ? 9 : 11`. Simple match shifts `rep3=rep2; rep2=rep1; rep1=rep0;
rep0=new`. Rep Match 0/Short Rep do not update reps; Rep 1 swaps rep1/rep0;
Rep 2 rotates rep2→rep1→rep0→rep2; Rep 3 rotates rep3→rep2→rep1→rep0→rep3.
Literals are decoded before state update; match lengths are decoded before
distance; error checks (`unpackSize == 0` on literal/simple/rep, empty window
on rep, distance bounds) are in `§"LITERAL symbol"`, `§"Simple Match"`,
`§"Rep Match"`, and `§"The match symbols copying"`. A match whose length
would exceed known remaining size is copied/truncated then returns an error in
the spec's sample; our fail-closed decode should return the error without
trusting partial output.

**Decoding modes** (`§"LZMA Decoding modes"`): three
`(unpackSizeDefined, markerIsMandatory)` combinations: (1) unknown size,
marker mandatory — stop at EOPM; (2) known size, marker optional — stop when
known bytes decoded if `Code == 0` (`IsFinishedOK`), else accept EOPM; (3)
known size, marker mandatory. A stream whose known size is wrong is an error
in all modes (`tests/files` `bad-too_small_size-without_eopm-*`,
`bad-too_big_size-with_eopm.lzma`, `bad_unknown_size-without_eopm.lzma`).

**RAM sizing** (`§"The RAM usage"`): probability arrays =
`1846 + 768 * (1 << (lc + lp))` 11-bit counters; with 16-bit storage:
`4 KiB + 1.5 KiB * (1 << (lc + lp))`. Default lc=3,lp=0 is 16 KiB total;
`lc=8,lp=4` max is 6148 KiB; with LZMA2's `lc+lp <= 4` the max is 28 KiB.
LZMA2's `§"The new scheme to encode LZMA properties"` gives the dictionary
byte formula and the `lc+lp <= 4` limit (and recommends it for any new
format). Note the same section's "two bytes" description is the properties
concept, not the actual LZMA2 chunk header layout (whose sizes and reset bits
are in §1.2).

## 2. Requirements matrix

The `.xz` spec has no single compliance paragraph; the MUSTs below are the
per-field obligations from §1.2 and §§2-6. The LZMA spec is a DRAFT; its
normative prose uses must/should and pseudocode. Every row cites its file and
section.

### 2.1 `.xz` decoder (XD)

| # | requirement | cite |
|---|---|---|
| XD1 | Fixed fields little-endian; VLI limited to 63 bits and 9 bytes; a multi-byte VLI ending in `0x00` or exceeding 9 bytes is invalid | `xz-file-format.txt §1.2` |
| XD2 | Input must consist of one or more Streams; each Stream is Header, 0+ Blocks, Index, Footer; every field size multiple of 4; valid file size multiple of 4 | `§2`, `§2.1` |
| XD3 | A standalone decoder SHOULD support multiple Streams and Stream Padding; embedded decoders usually stop after the first Stream | `§2` |
| XD4 | Stream total size and total uncompressed size MUST be < 2^63; maximum Index size 16 GiB; multi-stream limits MAY be applied file-wide | `§2.1` |
| XD5 | Header Magic Bytes mismatch MUST error | `§2.1.1.1` |
| XD6 | Stream Flags byte 0 is null; byte 1 bits 4-7 reserved MUST be zero (any set MUST error); Check ID bits 0-3 | `§2.1.1.2` |
| XD7 | Header CRC32 (LE, over flags) mismatch MUST error | `§2.1.1.3` |
| XD8 | Footer CRC32 (LE, over Backward Size + flags) mismatch MUST error | `§2.1.2.1` |
| XD9 | Footer Backward Size MUST match real Index size (`(stored+1)*4`) | `§2.1.2.2` |
| XD10 | Footer Stream Flags MUST equal Header Stream Flags, else error | `§2.1.2.3` |
| XD11 | Footer Magic Bytes `59 5A` MUST be verified as the last step, else error | `§2.1.2.4` |
| XD12 | Stream Padding: only null bytes, size multiple of 4, empty allowed, violations MUST error; trailing non-empty padding allowed; stale Stream Padding must be handled by backward parsers | `§2.2` |
| XD13 | Block Header Size byte in `[0x01,0xFF]` means `(byte+1)*4` bytes (min 8, max 1024); `0x00` indicates Index, not a Block | `§3.1.1`, `§4.1` |
| XD14 | Block Flags: bits 0-1 = filter count - 1 (1..4); bits 2-5 reserved MUST zero or error; bits 6/7 mark Compressed/Uncompressed Size fields | `§3.1.2` |
| XD15 | Compressed Size, when present, MUST be non-zero and match real Compressed Data size; Uncompressed Size, when present, MUST match real output size | `§3.1.3`, `§3.1.4` |
| XD16 | Filter IDs `>= 2^62` MUST never appear in a Block Header; per-filter properties size is explicit | `§3.1.5` |
| XD17 | Block Header Padding MUST be all zero; any nonzero byte MUST error | `§3.1.6` |
| XD18 | Block Header CRC32 (LE, over header excluding CRC) MUST match; verify before parsing contents | `§3.1.7` |
| XD19 | Block Padding MUST be 0-3 null bytes to make the Block a multiple of 4; any nonzero MUST error | `§3.3` |
| XD20 | Check type/size come from Stream Flags; Check is over original uncompressed data; mismatch MUST error; unsupported type SHOULD warn/error | `§3.4` |
| XD21 | Index Indicator is `0x00`; Number of Records MUST equal the real Block count | `§4.1`, `§4.2` |
| XD22 | Every Index Record's Unpadded Size and Uncompressed Size MUST match the real Block values once all Blocks are decoded; partial/random-access decode MUST verify processed sizes do not exceed stored sizes | `§4.3` |
| XD23 | Unpadded Size = Header + Compressed Data + Check (excludes Block Padding), MUST be non-zero, minimum 5 | `§4.3.1` |
| XD24 | Index Padding MUST be 0-3 null bytes to a multiple of 4; nonzero MUST error | `§4.4` |
| XD25 | Index CRC32 (LE, over index excluding CRC) MUST match | `§4.5` |
| XD26 | Filter chain order is decoder reverse of header order; max 4 filters, max 3 non-last, max 2 non-last size-changing; chain restrictions MUST be taken into account | `§5`, `§5.2` |
| XD27 | LZMA2 filter is ID `0x21`, 1-byte property; bits 0-5 dictionary code, bits 6-7 reserved MUST zero; code 0..40 valid, code > 40 invalid; LZMA2 allowed only as the last filter | `§5.3.1` |
| XD28 | Decoder SHOULD support Check IDs None (0x00) and CRC32 (0x01); other defined checks optional; unsupported check SHOULD warn/error | `§2.1.1.2` |
| XD29 | CRC32 and CRC64 are the §6 algorithms (polynomials 0xEDB88320 / 0xC96C5795D7870F42, reflected, complement in/out) and checks are stored LE; SHA-256 stored as 32 raw bytes | `§3.4`, `§6`, `§2.1.1.2` |
| XD30 | `xz` block data is LZMA2 per §1.2: control `0x00` EOPM, `0x01/0x02` uncompressed with/without dict reset, `0x03..0x7F` invalid, `0x80..0xFF` LZMA chunk with 21-bit usz, 16-bit csz, reset mode, optional props; uncompressed 1..65536 bytes, LZMA usz 1..2 MiB, csz 1..65536; first chunk resets dictionary; props required after dictionary reset; `lc+lp <= 4`; LZMA-level EOPM inside a chunk invalid; chunk sizes exact | **reference-defined**: `xz-file-format.txt §5.3.1` (filter property only) + liblzma 5.8.4 `src/liblzma/lzma/lzma2_decoder.c`; LZMA property limit `lzma-specification.txt §"The new scheme to encode LZMA properties"` |
| XD31 | LZMA1 core inside LZMA2: window/distance bounds, range decoder init/normalize, 11-bit probabilities, literal/length/distance trees, 12-state machine, 4 reps, size/end checks (§2.2 below for the row set) | `lzma-specification.txt §§"Sliding Window"`, `"Range Decoder"`, `"The Bit Decoding with Probability Model"`, `"The Binary Tree of bit model counters"`, `"The Literal Decoding"`, `"The match length decoding"`, `"The match distance decoding"`, `"The main loop of decoder"`, `"Simple Match"`, `"Rep Match"`, `"The match symbols copying"` |

### 2.2 LZMA1 core decoder (L; required by LZMA2 and, if added, `.lzma`)

| # | requirement | cite |
|---|---|---|
| L1 | Match distance <= dictionary size and <= bytes already decoded; matches copy byte-by-byte (overlap repeats); max real match distance 2^32 - 1; zero-based `0xFFFFFFFF` is the EOPM | `lzma-specification.txt §"Sliding Window"`, `§"The match distance decoding"` |
| L2 | Range decoder: 5-byte init, first byte must be zero (else stop/error), Code BE 32-bit, Range 0xFFFFFFFF; Code == Range sets Corrupted (spec says decoders must ignore Corrupted; encoder must avoid it); normalize when Range < 2^24; direct bits per pseudocode; `IsFinishedOK` is Code == 0 | `§"Range Decoder"` |
| L3 | Probability counters are 11-bit initialized to 0x400; bit update shift 5: 0 increases by `(2048 - prob) >> 5`, 1 decreases by `prob >> 5`; normalize after each bit | `§"The Bit Decoding with Probability Model"` |
| L4 | Normal and reverse bit trees decode per pseudocode; reverse tree LSB-first | `§"The Binary Tree of bit model counters"` |
| L5 | Literal decoder: `1 << (lc+lp)` tables of `0x300` counters; context formula; prev byte 0 when empty; matched-literal path when `state >= 7` using match byte at rep0+1; normal path otherwise | `§"The Literal Decoding"` |
| L6 | Length decoder: Choice/Choice2, LowCoder/MidCoder 3-bit trees per posState, HighCoder 8-bit; zero-based 0..271, real length +2 (2..273); separate match and rep instances | `§"The match length decoding"` |
| L7 | Distance decoder: posSlot 6-bit tree selected by `min(len,3)`; posSlot<4 direct; 4..13 reverse tree at `PosDecoders + dist - posSlot`; >=14 direct bits plus 4-bit AlignDecoder; real distance = dist+1; EOPM at 0xFFFFFFFF | `§"The match distance decoding"` |
| L8 | 12 states, state 0 at start; 4 reps initialized 0; posState from TotalPos & ((1<<pb)-1); state2 = state<<4 + posState; IsMatch/IsRep/IsRepG0/IsRep0Long/IsRepG1/IsRepG2 flow; state updates and rep rotation for Simple/Rep0-3/ShortRep; short rep copies one byte from rep0+1 | `§"The main loop of decoder"`, `§"LITERAL symbol"`, `§"Simple Match"`, `§"Rep Match"` |
| L9 | Size/error checks: literal when known remaining size 0 is error; simple match when remaining 0 is error; rep match with empty window is error; simple match distance must be < dictSize and within decoded output; a match longer than known remaining size is an error; EOPM checks IsFinishedOK | `§"LITERAL symbol"`, `§"Simple Match"`, `§"Rep Match"`, `§"The match symbols copying"`, `§"The match distance decoding"` |
| L10 | `.lzma` header, if that format is exposed: 13 bytes (props, dict LE, uncompressed LE); props `(pb*5+lp)*9+lc` < 225; lc 0..8, lp 0..4, pb 0..4; dict < 4096 clamped to 4096; size all-ones means unknown + EOPM; known size stops at exact count and also reads EOPM if present; three decoding modes | `§"lzma file format"`, `§"LZMA Decoding modes"` |
| L11 | LZMA2's additional property limit `lc + lp <= 4` (and liblzma's `lc <= 4`, `lp <= 4`, `pb <= 4`); max probability state 28 KiB | `lzma-specification.txt §"The new scheme to encode LZMA properties"`, `§"The RAM usage"`; liblzma `lzma_common.h`, `lzma_decoder.c` |
| L12 | Range decoder's `Corrupted` rule: the spec says another decoder "must also ignore" it for full reference-output compatibility; the reference decoder does not reject it | `§"Range Decoder"` (T5) |

### 2.3 `.xz` encoder (XE)

| # | requirement | cite |
|---|---|---|
| XE1 | Emit a valid Stream: Header, 0+ Blocks, Index, Footer; every field size multiple of 4; total file multiple of 4; Stream size/uncompressed total < 2^63 | `xz-file-format.txt §2`, `§2.1` |
| XE2 | Header magic `FD 37 7A 58 5A 00`; Stream Flags byte0=0, high nibble=0, Check ID low nibble; CRC32 LE over flags | `§2.1.1.1`-`§2.1.1.3` |
| XE3 | Footer CRC32 LE over Backward Size+flags; Backward Size = `index_bytes / 4 - 1`; flags copy header; footer magic `59 5A` | `§2.1.2.1`-`§2.1.2.4` |
| XE4 | Block Header size byte valid; reserved flag bits zero; filter count 1..4; sizes VLI if present, Compressed Size non-zero and exact, Uncompressed Size exact; header padding zero; header CRC32 LE exact | `§3.1.1`-`§3.1.7` |
| XE5 | Block Padding 0-3 zero bytes to Block multiple 4; Check written over original uncompressed data per Stream Flags check type | `§3.3`, `§3.4` |
| XE6 | Index indicator 0, record count, records of (Unpadded Size, Uncompressed Size), padding zero, CRC32 LE; unpadded = header + compressed + check; records match blocks | `§4.1`-`§4.5` |
| XE7 | Only valid filter IDs/properties emitted; LZMA2 ID `0x21`, one property byte with dictionary code <=40 and reserved bits zero; no filter ID >= 2^62; LZMA2 last | `§3.1.5`, `§5.3.1` |
| XE8 | VLI encoding minimal (no trailing zero group, <=9 bytes, <=63 bits); fixed ints little-endian | `§1.2` |
| XE9 | LZMA1 encoder: first range byte zero; matches respect dict/output bounds; valid state/probability evolution; match lengths 2..273; EOPM only in modes that allow it; `EOPM` distance 0xFFFFFFFF | `lzma-specification.txt §"Range Decoder"`, `§"Sliding Window"`, `§"The match length decoding"`, `§"The match distance decoding"`, `§"LZMA Decoding modes"` |
| XE10 | LZMA2 chunks: control/size/props/reset layout per §1.2; LZMA chunk usz 1..2 MiB, csz 1..64 KiB; uncompressed chunk 1..64 KiB; first chunk must reset dict; after dict reset next LZMA chunk must carry props; state reset when props change; end with `0x00`; no LZMA-level EOPM inside chunk; chunk sizes exact | **reference-defined**: liblzma `lzma2_encoder.c`/`lzma2_decoder.c`; `xz-file-format.txt §5.3.1` |
| XE11 | Emitted Check may be None/CRC32/CRC64/SHA-256; each is over the uncompressed data; the default policy is CRC64 (out of class, our choice; xz CLI/Python default) | `§2.1.1.2`, `§3.4`, `§6` |
| XE12 | Emitted properties `lc/lp/pb` obey LZMA2 (`lc+lp <= 4`, liblzma ranges 0..4, pb 0..4) | `lzma-specification.txt §"The new scheme to encode LZMA properties"`; liblzma `lzma_common.h` |

## 3. Spec-vs-reference divergences and decisions

- **T1 — dictionary size range and the buffer policy.** Spec: code 0..40 =
  4 KiB .. 4 GiB-1 (`xz-file-format.txt §5.3.1`); xz CLI encoder accepts
  `--lzma2=dict` 4 KiB..1536 MiB (`xz --long-help`, verified: 4095 rejected
  with "must be in the range [4096, 1610612736]", 4096/5000/64 KiB/1 MiB
  accepted; 5000 and 100000 round up to codes 1 and 10); liblzma encoder
  rejects `dict_size < 4096` and `4294967295` (Python probe: 4096..2^30 OK,
  0/1/4095/2^32-1 rejected). Presets use 256 KiB..64 MiB. The library's
  caller-owned buffer cap is a policy, not the format's limit: a stream
  declaring more than the instantiated buffer is `DictionaryTooLarge` before
  any block byte (recorded as OQ3).
- **T2 — unknown/reserved check IDs.** Spec: SHOULD warn or error (`§2.1.1.2`,
  `§3.4`). Observed on `unsupported-check.xz` (Check ID `0x02`, plus check
  bytes `43a3a215`): xz CLI decodes 13 bytes, prints "Unsupported type of
  integrity check; not verifying file integrity", exit 2; Python
  `lzma.decompress` decodes and returns the 13 bytes silently; liblzma's
  `check.c` `available_checks[0x02]` is `false` and `lzma_check_update` is a
  no-op for it. Our fail-closed posture: reject with `UnsupportedCheck` at
  Stream Header, before output; all four defined checks (None, CRC32, CRC64,
  SHA-256) supported. Recorded decision.
- **T3 — LZMA2 chunk format is reference-defined.** Neither vendored spec
  defines the chunk headers (premise correction 3). Cite liblzma
  `lzma2_decoder.c`/`lzma2_encoder.c` (0BSD) as the wire authority; the
  `tests/files` README describes every corner (bad-1-lzma2-1..11,
  good-1-lzma2-1..5). If the parent wants a single-spec citation discipline,
  either accept the source cite or add a short `docs/specs` extract (not done
  here; OQ8).
- **T4 — LZMA properties bounds: spec vs liblzma vs std.** LZMA spec:
  `lc [0,8]`, `lp [0,4]`, `pb [0,4]` (`§"lzma file format"`), and LZMA2 adds
  `lc+lp <= 4` (`§"The new scheme..."`). liblzma `is_lclppb_valid` enforces
  `lc <= 4`, `lp <= 4`, `lc+lp <= 4`, `pb <= 4` for both LZMA2 and `.lzma`
  (`lzma_common.h`, `lzma_decoder.c`), and `xz --long-help` says lc/lp/pb
  0-4; `xz --lzma2=lc=4,lp=1` exits 1 "The sum of lc and lp must not exceed
  4"; `lc=5` exits 1 "must be in the range [0,4]". A hand-crafted `.lzma`
  header with props byte `0x5f` (lc=5, lp=0, pb=2) fails Python with "Input
  format not supported by decoder" and xz CLI with "File format not
  recognized"; `doc/lzma-file-format.txt` says XZ Utils requires `lc+lp <= 4`
  (it does not mention its extra `lc <= 4`). Zig std's LZMA1 `Properties`
  allows `lc <= 8`, `lp <= 4`, `pb <= 4` (its `lzma.Decode` allocates
  `0x300 << (lc+lp)` counters, up to ~6 MiB). Decision: LZMA2 must enforce
  `lc <= 4, lp <= 4, lc+lp <= 4, pb <= 4` (it is the only LZMA2-compatible
  range liblzma emits); if a raw `.lzma` namespace is ever added, decide
  full-spec vs liblzma range (recommend liblzma range initially, or call
  full-spec with a caller buffer; OQ6).
- **T4a — LZMA literal matched-state prose vs pseudocode.** The prose says
  "If (State > 7)" (`§"The Literal Decoding"`), but the same section's C code
  uses `if (state >= 7)` and liblzma uses `state < 7` for literal states.
  Follow the code/reference: `state >= 7` (states 7..11 are match/non-literal
  states). Record in the error/test notes; no parent decision needed unless
  strict prose reading is required.
- **T5 — range decoder `Corrupted` flag.** The LZMA spec requires another
  decoder to ignore `Corrupted` to match the reference decoder's output
  (`§"Range Decoder"`); liblzma doesn't even carry the flag (its bit/range
  macros check real invariants, and `rc_is_finished` checks `code == 0`).
  The first-byte-nonzero condition is a hard error. Recommendation: follow
  the spec (ignore the flag) and let range-coder end checks, distance checks,
  size checks, and the xz Check catch corruption; a valid stream never sets
  it (spec: encoder "is required to create only such LZMA streams ... where
  the Corrupted variable is set to true" never). Parent may prefer fail-closed
  error on `Code == Range`; record either way.
- **T6 — `.lzma` known-size heuristic.** Spec allows any non-all-ones 64-bit
  size; XZ Utils rejects known sizes >= 2^38 (256 GiB) in `picky` mode
  (`alone_decoder.c`, `doc/lzma-file-format.txt`); liblzma accepts unknown
  size with no limit. If `.lzma` is exposed, this is a policy decision
  (recommend accept any size, bounded by caller target/buffer, rather than
  copy XZ Utils' heuristic).
- **T7 — multi-stream, stream padding, trailing bytes, empty input.** Spec:
  standalone file is one or more Streams + padding; decoder SHOULD support
  multiple Streams/Padding; Stream Padding only nulls, multiple of 4, trailing
  non-empty allowed (`§2`, `§2.2`). Probes:
  - xz CLI: accepts concatenated Streams (including different check types),
    4/8/12 trailing zero bytes, 4-byte padding between streams; rejects
    1/2/3 trailing zeros (`Compressed data is corrupt`) and trailing garbage
    (`Unexpected end of input`, exit 1, after emitting the first stream);
    rejects 0-byte input ("File format not recognized"); `--single-stream`
    decodes only the first.
  - Python `lzma.decompress`: concatenated without padding returns both
    (`AAABBB`); with 4-byte padding between Streams returns only the first
    (`AAA`, silently); trailing 4/8 zeros raises `LZMAError: Compressed data
    ended before the end-of-stream marker was reached`; trailing `XYZ` or
    `0000XYZ` silently returns `AAA`; `good-0pad-empty.xz` (trailing 4 zero
    bytes) raises the same error. These are Python wrapper loop quirks, not
    liblzma verdicts; Python is not the multi-stream oracle.
  - xz fixtures: `good-0-empty.xz` 32B, `good-0pad-empty.xz` 36B,
    `good-0cat-empty.xz` 64B, `good-0catpad-empty.xz` 68B; `bad-0pad-empty.xz`
    (5-byte padding) and `bad-0catpad-empty.xz` (5-byte between) rejected;
    `bad-0cat-alone.xz`, `bad-0cat-header_magic.xz` rejected with rc=1.
  Recommendation: `Reader` consumes one Stream exactly through the Footer
  magic and leaves trailing bytes unconsumed (like gzip/zlib/brotli);
  `Reader.streamAll` walks concatenated Streams and Stream Padding (nulls in
  four-byte groups), errors on garbage/partial group; one-shot
  `decode.decompress` decodes the first Stream only and ignores bytes after
  it (gzip/zlib/brotli convention) or requires exact? Parent decision; empty
  input is `Truncated` for Reader/decompress, `streamAll` treats zero-byte
  input as zero streams (house precedent) — decide explicitly.
- **T8 — Index verification without storing every record.** Spec MUST verify
  all Index Records match real block sizes (`§4.3`) and gives the constant-
  memory hash hint (`§4.3`); liblzma `index_hash.c` hashes the two
  little-endian 64-bit sizes with SHA-256, compares both hashes, and checks
  count/block-size/uncompressed-sum `<= LZMA_VLI_MAX` (2^63-1). Recommendation:
  same shape (hash both sequences as fixed 16-byte LE pairs with SHA-256; our
  SHA-256 state is already present when check=SHA-256), or store records only
  if caller buffer; hash is constant memory and matches liblzma. Also enforce
  Unpadded Size >= 5 and sum limits (`bad-1-index-huge-uncomp.xz`,
  `bad-3-index-uncomp-overflow.xz`).
- **T9 — block size fields and header sizes.** Both optional fields are
  legal (`§3.1.2`-`§3.1.4`); probes show xz CLI file input emits a 20-byte
  header with both sizes (flags `0xc0`) while Python emits a 12-byte header
  with neither (flags `0x00`). For a streaming `Writer`, omitting the fields
  lets the header be written once without backpatching; liblzma/Python do
  this. Recommendation: emit minimal 12-byte block header with flags 0 in
  both one-shot and Writer; the decoder must accept any combination (fixtures
  good-1-block_header-1/2/3 cover both/compressed-only/uncompressed-only).
  Empty input: xz CLI and Python emit the 32-byte zero-block Stream (all four
  check variants verified); recommend same (single empty LZMA2 block is legal
  per `good-1-lzma2-5.xz` but differs from the CLI's bytes).
- **T10 — encoder preset class and byte parity.** See §4.2. Byte parity with
  xz CLI is not realistic without porting liblzma's match finder + optimum
  parser (and would contradict the spec-first posture); class pin:
  valid streams + comparable ratio at a named preset, measured. Recommendation:
  first seat `xz -1` class (or `-3`; same fast-mode family, see §4.2).
- **T11 — LZMA2 first-chunk / props ordering** (reference-defined, not
  obvious from spec). A `.xz` stream can begin with an uncompressed chunk
  `0x01` (dictionary reset), followed by an LZMA chunk with control `0xC0`
  (state reset + props) — `good-1-lzma2-3.xz`; or begin with LZMA `0xE0`
  (dict reset + state reset + props). A block with an empty LZMA2 stream
  (`00`) is valid (`good-1-lzma2-5.xz`), even with zero uncompressed size.
  A decoder that assumes the first chunk is `0xE0` fails fixtures. Recorded
  in XD30/XE10.
- **T12 — Stream Flags first byte.** Spec says "always a null byte" (not an
  explicit MUST in that sentence); liblzma rejects nonzero; treat as error
  (`BadStreamFlags`). Same for block flag reserved bits and LZMA2 props
  reserved bits (those are explicit MUSTs).
- **T13 — filter scope.** Spec permits BCJ/Delta chains before LZMA2;
  `good-1-3delta-lzma2.xz`, `good-1-delta-lzma2.tiff.xz`,
  `good-1-arm64-lzma2-1/2.xz`, `good-1-empty-bcj-lzma2.xz` all decode with
  xz/Python. Our scope is LZMA2 only; these are refused with a named
  `UnsupportedFilter` (well-formed but unsupported, not corrupt). The xz
  fixtures `unsupported-filter_flags-1/2/3.xz` (unknown ID 0x7F; Delta-only
  chain where Delta is last; two LZMA2 filters where LZMA2 is not last) are
  also refused; xz CLI reports `Unsupported options`, exit 1, and Python
  raises `Invalid or unsupported options`.
- **T14 — xz 5.8.4 LZMA2 encoder bug** (GHSA-vhhh-g38j-pr8q; fixed 5.8.5)
  affects the oracle encoder, not the decoder. See OQ10.

## 4. Design proposals

### 4.1 Decoder design

**Scope.** `.xz` Streams whose blocks have exactly one LZMA2 filter (`0x21`)
with valid properties. All other filter lists (BCJ, Delta, custom, LZMA2 not
last, >1 filter) fail `UnsupportedFilter` at Block Header parse, before any
compressed data. All four defined Check types are supported and verified;
reserved Check IDs fail `UnsupportedCheck` at Stream Header. Checks are
verified at the end of each Block (fail closed: output is unverified until the
Check and Index/Footer pass; one-shot `target` is unspecified on error;
streaming callers must read to clean end, like zlib/gzip).

**Layering inside `src/xz/`** (no public second namespace; see OQ2):

- `range.zig`: LZMA range decoder primitives (5-byte init, normalize, bit,
  direct bits, bit trees, reverse trees).
- `lzma.zig`: LZMA1 model state (probability tables, literal/length/distance
  trees, 12-state machine, 4 reps) over a dictionary-history interface
  (push literal, copy match, read byte at distance), with `resetState` and
  `setProperties` methods for LZMA2 chunk modes. No allocator; the probability
  tables are comptime fixed for LZMA2 `lc+lp <= 4`:
  `1846 + 768 * 16 = 14,134` CProb counters, **28,268 bytes** (the LZMA spec
  rounds this to 28 KiB; default lc3/lp0 is `(1846 + 768*8) * 2 = 15,980`
  bytes, the LZMA spec's 16 KiB). If a later public
  `.lzma` namespace allows `lc+lp > 4`, that table must become a caller
  buffer or a separate type; LZMA2 never needs it.
- `lzma2.zig`: chunk control state machine (control byte, sizes, props, reset
  modes, exact compressed/uncompressed accounting, EOPM), driving
  `lzma.Decode` and a dictionary writer. No `AccumBuffer`.
- `container` / `frame`: Stream Header/Footer, VLI, Block Header parse/CRC,
  Block Padding, Check state (CRC32 from `internal`, CRC64 in `xz/crc64.zig`,
  SHA-256 via `std.crypto.hash.sha2.Sha256`), Index read/hash/verify,
  multi-stream walk and Stream Padding.
- `decode.zig`: one-shot `decode.decompress(source, target)`;
  `Reader.zig`: streaming `std.Io.Reader`; `encode.zig` + `Writer.zig`: the
  encoder; `golden.zig`, `fuzz.zig`, `bench.zig`, `oracle.zig`.

**Caller-owned dictionary for streaming.** Mirror `zstd.Reader.Buffer(comptime
window_len: usize)` (which is already the house pattern for a byte-sized
window parameter; brotli's `Buffer(window_wbits)` is the log form):

```text
xz.Reader.Buffer(comptime dict_len: usize) type
    // { ring: [dict_len]u8, probs: Lzma1Probs (28,268 bytes), ... }
xz.Reader.default_dict_len: usize = 8 * 1024 * 1024 // xz -6 / liblzma default
xz.Reader.DefaultBuffer = Buffer(default_dict_len)
xz.Reader.init(comptime dict_len: usize, input: *Io.Reader, buffer: *Buffer(dict_len)) Reader
```

- `dict_len` is the capacity the caller provides; require `dict_len >= 4096`
  (the format minimum) and allow any value, with `Buffer(64 * 1024 * 1024)`
  for `xz -9` streams and `Buffer(6 * 1024)` / non-power-of-two sizes legal
  (LZMA2's 41 sizes include 6 KiB, 12 KiB, 24 KiB...). Wrap with `if (pos ==
  len) pos = 0` rather than a mask; the parser need not round the ring.
- The Stream Header carries no dictionary size; the first Block's LZMA2
  filter property is where the dictionary size first appears (`§5.3.1`). If
  `declared_dict > dict_len`, fail `DictionaryTooLarge` at the Block Header,
  before any LZMA2 chunk byte or output. This is the analogue of brotli's
  `WindowTooLarge` and is the amplification guard. A stream declaring 4 GiB
  cannot cause a 4 GiB allocation in a decoder whose caller instantiated
  `Buffer(8 MiB)`.
- Default choice: `8 MiB` matches xz's default preset 6, liblzma's
  `LZMA_DICT_SIZE_DEFAULT = 1 << 23`, and Python's default; it is the same
  8 MiB scale as zstd's default window. xz -9 (64 MiB) needs an explicit
  `Buffer(64 MiB)`; document that clearly (the brotli research chose 24 for
  the CLI's pipe behavior; xz's CLI default is 8 MiB and `xz -9` is explicit).
  The alternative (default 64 MiB) matches all presets but makes the default
  buffer 8x larger; recommend 8 MiB and let the API sketch decide (OQ3).
- **One-shot `decode.decompress(source, target)` needs no dictionary buffer.**
  The LZMA spec itself notes the full-output-buffer decoder can use the
  output buffer as the sliding window (`lzma-specification.txt §"The RAM
  usage for Sliding Window"`: "If we decode full LZMA stream to one output
  buffer in RAM, the decoder can use that output buffer as sliding window").
  `target` is the output cap; the decoder reads match bytes from `target`
  (tracking `dict_reset_pos` so a reset forbids reaching before it, and
  distance checks still enforce `distance <= declared_dict_size` and
  `distance <= produced_in_epoch`). `target` is also the cap: oversize fails
  `BufferTooSmall` before writing past it. The fixed probability state is
  ~28 KiB of stack; if the parent wants stack relief for small threads, a
  `decode.Buffer` (28 KiB) + `decompressBuffered` can mirror brotli, but
  28 KiB is comfortable on the repo's normal stacks. This avoids carrying an
  8 MiB ring on the one-shot stack (the AGENTS.md warning about an 8.4 MiB
  stack local).
- **Streaming output.** `Reader` decodes into its `Io.Reader` serving buffer
  and mirrors bytes into the ring (or decodes into the ring and serves from
  it); either way every output byte is hashed once for the Block Check and
  written once to the ring (that is two stores, or one store + one copy; the
  perf pass can choose the ring-as-staging shape). `Reader.err` carries the
  detailed error; the `Io` interface reports `ReadFailed`/`EndOfStream`.
- **Exact boundary.** One `Reader` consumes one Stream through the Footer
  magic and leaves trailing bytes unread (`zstd.Reader.streamFrame`/gzip
  `streamMember` pattern). `Reader.streamAll` walks: end of input = clean
  end; Stream Padding (groups of 4 zero bytes) is consumed; next bytes must
  start a Stream Header (`BadStreamStart` otherwise); truncated stream ->
  `Truncated`. One-shot `decompress` decodes the first Stream and ignores
  trailing bytes (gzip/zlib/brotli precedent); if the parent wants exact
  trailing rejection in one-shot, `decompressCounted` returning `source_len`
  is the brotli precedent. Empty input: `Truncated` from `decompress`/`Reader`;
  `streamAll` may treat zero bytes as zero streams (house precedent; xz spec
  says standalone files have one or more Streams — decide).
- **Checksum kernels.** CRC32 is already `src/gzip/crc32.zig`'s slice-by-16
  kernel; xz is the second user, so the house rule ("Shared primitives go to
  `src/internal/` only when two codecs need them") says lift the raw kernel
  (`crc32(crc, bytes)`, `foldRaw`, tables) to `src/internal/crc32.zig` and
  leave gzip's `Checksum` hook + ISIZE in `src/gzip/crc32.zig` (internal holds
  no codec-specific state). CRC64 (`poly 0xC96C5795D7870F42`, reflected,
  complement in/out, stored LE) is xz-only (so far): `src/xz/crc64.zig`, a
  slice-by-4/8 analogue of the gzip kernel; `std.hash.crc.@"CRC-64/XZ"` is
  the test reference (verified `CRC-64/XZ("123456789") =
  0x995dc9bbdf1939fa`, empty = 0, `"Hello\nWorld!\n" = 0xca963f9d11882eef`).
  SHA-256 uses `std.crypto.hash.sha2.Sha256` incremental (verify once in
  tests against `good-1-check-sha256.xz` and xz's empty digest
  `e3b0c442...`). Stream Header CRC32, Block Header CRC32, and Index CRC32
  all use the same CRC32 kernel over small metadata buffers; no separate
  kernel needed. Check state per Block: `none` no state, `crc32` u32 running,
  `crc64` u64 running, `sha256` Sha256 context.
- **Index constant-memory verification.** As T8: maintain a 32-byte SHA-256
  hash over each real Block's `(unpadded_size LE u64, uncompressed_size LE
  u64)` pair and another over the Index records' decoded pairs; compare at
  end; also count blocks and enforce each unpadded >= 5 and sums <= 2^63-1.
  (Note: liblzma feeds the raw `lzma_vli` values as native little-endian
  `uint64_t` pairs; use explicit LE u64 in our hash and pin against liblzma
  behaviour only through the size/count checks, since the hash algorithm is
  internal. The hash need only be collision-resistant; SHA-256 is already
  there.)
- **Error set proposal** (names to be settled in the API sketch; compose
  container + LZMA2 + LZMA detail like gzip's `DecompressError = flate... ||
  error{...}`):
  - One-shot additions: `BufferTooSmall`, `Truncated`, `BadMagic`,
    `BadStreamFlags`, `WrongStreamHeaderChecksum`, `WrongStreamFooterChecksum`,
    `WrongBlockHeaderChecksum`, `WrongIndexChecksum`, `WrongStreamFlags`
    (header/footer differ), `BadBackwardSize`, `BadBlockHeader`, `BadVli`,
    `WrongBlockSize`, `WrongUncompressedSize`, `UnsupportedFilter`,
    `BadFilterProperties`, `UnsupportedCheck`, `WrongChecksum` (block data
    Check), `BadPadding` (nonzero header/block/index padding or stream
    padding not multiple of four), `BadIndex`, `IndexMismatch`, `TrailingData`
    (if one-shot exact policy), `BadLzma2Control`, `BadLzma2Reset`,
    `BadLzmaProperties`, `InvalidRangeCode`, `CorruptInput` /
    `BadMatchDistance`, `UnexpectedEopm`, `DecompressedSizeMismatch`,
    `CompressedSizeMismatch`, `DictionaryTooLarge` (Reader only), plus
    `StreamTooLong` for a contiguous Io request past the buffer.
  - Streaming adds `ReadFailed`, `EndOfStream`, `BadStreamStart` (streamAll
    walk), `StreamTooLong`; `Reader.err` holds the specific error. `Reader`
    error set is one-shot's minus `BufferTooSmall` plus the streaming names
    (gzip/brotli precedent).
  - `CorruptInput` vs specific names: follow brotli's named-corruption style
    (§3 taxonomy) rather than zlib's single exit; map each `bad-*` fixture to
    a specific name where practical. Two checksum errors should stay distinct
    from metadata CRC errors (`WrongChecksum` = Block Check over data;
    `WrongBlockHeaderChecksum` = header structure).

**Amplification limits (tests, not comments).**

- Header-declared dictionary > caller `Buffer(dict_len)` -> `DictionaryTooLarge`
  before any block payload.
- Block header max 1024 bytes; parse fields with bounds; no allocation from
  `Compressed Size` / `Uncompressed Size` / Index `Number of Records` /
  `Uncompressed Size` — those are validated, never trusted; output is capped
  by `target` (one-shot) or the caller's sink; Index record count walks the
  input sequentially (no preallocation); sums checked against 2^63-1.
- LZMA2 chunk sizes bounded: compressed 1..65536, uncompressed 1..2,097,152;
  no growable staging buffer (unlike std's `AccumBuffer`); exact chunk-size
  accounting rejects overruns and underruns (`bad-1-lzma2-9/10/11`).
- Distance checks on every match: `distance <= dict_size` and `distance <=
  produced_since_dict_reset`; `rep` distances share the same check; reject
  `distance == 0` / EOPM misuse (LZMA2 forbids LZMA EOPM).
- VLI max 9 bytes/63 bits and minimal; check sizes known from supported IDs
  only; unsupported check rejected before reading blocks.
- Compression amplification: a tiny stream can expand arbitrarily (xz has no
  ratio bound); the streaming API is unbounded by design, the one-shot API is
  bounded by `target.len`, and tests pin `BufferTooSmall` before any write
  past `target` with sentinel fill. Output checks: no byte past decoded
  length written.

### 4.2 Encoder design

**Target class and parity stance.** Byte parity with `xz` is not realistic
for a spec-first encoder: liblzma's output depends on its hash-chain/BT4 match
finder, optimum parser cost model, rep-match heuristics, and exact probability
updates; matching bytes means porting its encoder, not implementing the spec.
The plan's parity target is replaced by a **class pin**: valid streams in both
directions and comparable ratio at a named preset, measured on the committed
corpus. Recommendation: **first encoder seat = `xz -1` class** (fast mode,
dictionary 1 MiB, `lc=3 lp=0 pb=2`, hc4/lazy; liblzma preset: level 1, mode
FAST, mf HC4, nice_len 128, depth 8, dict 1 MiB). `xz -3` is the same fast-mode
algorithm with dict 4 MiB, nice_len 273, depth 48; it can be added as a
parameterized class later without changing the encoder architecture. `xz -6`
(dict 8 MiB, mode NORMAL, bt4, optimal parser) is a different parser and a
later seat (or not). The recommendation is flexible: if the parent wants one
seat closer to the default ratio, `xz -3` is the same implementation with
more memory/depth (4 MiB dict vs 1 MiB; hash-chain tables scale with dict).

Measured size context (local `/tmp` shapes, xz 5.8.4; not fleet claims):

| shape | bytes | -0 | -1 | -3 | -6 | -9 |
|---|---:|---:|---:|---:|---:|---:|
| repo docs (~148 KB text) | 148,123 | 56,956 | 53,372 | 52,032 | 48,912 | 48,912 |
| random-word text 1.28 MB | 1,275,346 | 247,080 | 237,500 | 198,484 | 145,708 | 145,708 |
| random 200 KB | 200,000 | 200,076 | 200,080 | 200,080 | 200,080 | 200,080 |
| repeated 8-byte pattern 200 KB | 200,000 | 176 | 180 | 180 | 180 | 180 |

Notice -1 vs -3 is 2.6% on the small text and 16% on the word text; -3 vs -6
is 6% and 27%. The class band must be set after the first encoder measurement
(e.g. "within N% of xz -1 at the same input" — do not claim a number before
measuring). The encoder's decoded streams are checked by xz CLI and Python;
determinism is required (two runs identical; xz has no timestamps or OS
fields).

**User options and levels.** House convention: numeric levels with
unimplemented values returning `error.Unimplemented`, never silent aliasing;
`Options` carries `check: Check = .crc64`, `level`/preset, and LZMA tuning
(`lc`, `lp`, `pb`, `dict_size` bounded, maybe `nice_len`/`depth` internal).
Default check CRC64 matches xz CLI and Python. If only one level is
implemented, name it by the CLI number (`1`, matching the -1 class; or `3` if
the parent chooses -3) and document the class pin. `maxCompressedLength`:
the xz container worst case for an LZMA2 block: LZMA2 uncompressed fallback
per 64 KiB chunk is 3 + 65536 bytes + end marker 1 ≈ input + 3 *
ceil(input/65536) + 1; block header 12 + block padding 3 + check max 32 +
header 12 + index (1+1+18+2+4 = ~26 max for one record) + footer 12 ≈ input
+ 3*ceil(input/65536) + ~100. Use a safe formula (e.g. `n + 3 *
ceil(n / 65536) + 128`) and test `maxCompressedLength` on random inputs
(the incompressible fallback path).

**LZMA encoder core.**

- **Range encoder** (inverse of §1.3): classic LZMA `low: u64`, `range: u32 =
  0xFFFFFFFF`, `cache: u8`, `cache_size: u64 = 1`; `encodeBit(prob, bit)`
  uses the same `bound = (range >> 11) * prob` and probability update, shifts
  low, `shiftLow` emits cache bytes with carry propagation; `directBits`
  encodes fixed bits; `flush()` emits 5 bytes (the first output byte is the
  required `0x00`). LZMA2 resets the range encoder at each chunk (`e0`/`c0`/
  `a0`/`80` chunk starts), which produces the chunk's 5-byte init + range
  bytes. LZMA1 `.lzma` would add an EOPM symbol (if that namespace exists).
- **Probability state and symbol emission**: same 11-bit counters, init
  0x400, update shift 5; literal coder (normal and matched path based on
  encoder state/reps), IsMatch/IsRep/IsRepG0/IsRepG1/IsRepG2/IsRep0Long,
  LenCoder and RepLenCoder, PosSlot for distance, reverse bit trees for
  posSlot 4..13 and 4-bit align; state/rep updates identical to decoder.
  The encoder must maintain the same state, reps, and literal context
  (previous byte, total position) to encode matched literals correctly.
- **Match finder / parsing**: ship a hash chain (4-byte hash, e.g. HC4 shape:
  hash head table + `prev` chain capped by `dict_size`, search depth 8..48,
  `nice_len` 128/273), greedy with lazy-lookahead (the xz fast mode family),
  checking rep0..rep3 candidates first (with their shorter cost) and
  preferring reps when distance saving justifies a slightly shorter match.
  Do not attempt the optimal parser (normal mode/bt4) in the first seat. The
  match finder's memory is caller-owned in the streaming `Writer.Buffer`
  (ring history + prev table), and on the stack/one-shot scratch for the
  one-shot if target/source is available as history; a 1 MiB dict hash chain
  needs about 4 MiB of `prev` positions plus hash head (design detail for the
  slice; keep it in `Writer.Buffer(dict_len)` and document the size).
- **LZMA2 chunking**: simplest valid strategy for the first encoder: emit
  chunks of at most 64 KiB of input (so a compressed chunk that shrinks is
  guaranteed `compressed_size < uncompressed_size <= 65536`, and the
  compressed-size hard cap is never hit mid-symbol); if the compressed result
  is `>=` the uncompressed size, emit an uncompressed chunk (`0x01` if first
  or after dict reset, `0x02` otherwise) instead and set state-reset-needed
  for the next LZMA chunk. First LZMA chunk: control `0xE0` (dict reset +
  state reset + props); subsequent LZMA chunks `0x80` mode (no reset) while
  state/props persist; after an uncompressed fallback, next LZMA chunk
  `0xA0` (state reset, no props); first chunk uncompressed `0x01` then first
  LZMA chunk `0xC0` (state reset + props). Chunk headers and EOPM `0x00` per
  §1.2. The 64 KiB chunking costs ~11 bytes per 64 KiB (~0.017%) on
  compressible data; it avoids the harder "stop at 64 KiB compressed output
  mid-symbol" logic and is fully valid (liblzma will decode it; it is a
  legal encoder choice). A later perf pass can raise chunk input to 2 MiB and
  split when compressed output nears 64 KiB (liblzma's shape).
- **Properties**: default `lc=3, lp=0, pb=2`; enforce `lc <= 4, lp <= 4,
  lc+lp <= 4, pb <= 4` for the LZMA2 props byte; dictionary size options
  accept valid LZMA2 codes (or round up to the next valid code, matching
  liblzma/Python probes: 4096→code 0, 5000→code 1 (6 KiB), 100000→code 10
  (128 KiB)); expose/recommend a valid size and document rounding.
- **Container emission** (single block, single stream): Stream Header (flags
  check ID, CRC32); minimal Block Header (12 bytes, flags 0, filter `0x21`,
  props size 1, dict code, 3 zero padding, CRC32); LZMA2 chunks; `0x00`; block
  padding 0..3 zeros; Check over uncompressed data; Index (indicator 0,
  count 1, unpadded size, uncompressed size, padding zeros, CRC32); Footer
  (CRC32 over backward size+flags, backward size = index_bytes/4 - 1, flags,
  `YZ`). Empty input: zero-block Stream (32 bytes, matching xz CLI/Python)
  with the selected Check ID; the index has count 0, 2 padding zeros, CRC32.
  Unpadded Size = 12 (header) + LZMA2 stream bytes + check_size; block padding
  is computed from 12 + LZMA2 stream bytes to the next multiple of 4 (check
  sizes are multiples of 4). All fields VLI minimal, little-endian fixed
  ints. Check default CRC64; `none`, `crc32`, `sha256` selectable.
- **Streaming Writer buffer**: `Writer.Buffer(comptime dict_len: usize)` holds
  the history ring and match-finder tables (plus staging for one 64 KiB
  chunk and range-encoder output); `Writer` streams chunks as input arrives,
  maintains Check and compressed/uncompressed counts and the block unpadded
  size, and writes Index/Footer at `finish()`. Since the block header omits
  sizes, no backpatching is needed; only one block's counts are carried. The
  one-shot `encode.compress` can use a caller-provided `encode.Buffer` or
  target/source history (like zstd one-shot); if it takes no buffer, its
  match finder state can use source as history and a hash table on stack/heap
  — API sketch decides; the 1 MiB dict's tables are MiB-scale, so an explicit
  `encode.Buffer(dict_len)` or `compressBuffered` pattern is preferable to a
  hidden stack local (AGENTS.md's 8 MiB stack lesson).

### 4.3 API sketch proposal (for the README the parent writes; not code)

**Namespace decision: recommend `compress.xz` only.** The barrel's house rule
is one namespace per codec exposing exactly `{Reader, Writer, encode, decode}`;
the plan's architecture says one directory per codec and one module. `.xz` is
the container and the practical surface; raw LZMA1 `.lzma` is a legacy format
whose spec includes three size/EOPM modes and a wider `lc/lp` range, and raw
LZMA2 alone has no standard standalone container (it is a filter inside xz/7z).
Recommend `src/xz/` with the LZMA1/LZMA2 core as **private files inside the
same directory** (like `src/flate/`'s internal modules, but not a separate
public namespace). This avoids a second API surface (and second README, second
oracle, second fuzz/bench set) before the xz surface is proven. If Matt wants
`.lzma` later, a `compress.lzma` namespace can wrap the same internal files
(`src/lzma/` or shared internal) with its 13-byte header and its own README;
do not ship `compress.lzma2` (no standard standalone framing). The layering is
therefore **x-z over an internal LZMA core**, analogous to gzip/zlib over
flate except the core is not exported (flate is a public codec with its own
raw format; LZMA2 is not a public standalone format here). If the parent
prefers the flate precedent literally (public `compress.lzma` + `compress.xz`
over it), the internal modules can be lifted with the same file split; the
recommendation is `compress.xz` only for the first landing.

Proposed namespace shape (names/tuning for the parent's README sketch):

```text
compress.xz
  encode.Options { check: Check = .crc64, level: Level = .@"1" (or .@"3"), ... }
  encode.Level   // implemented CLI-scale number; unimplemented -> .Unimplemented at boundary
  encode.Check   // enum(u4) { none=0, crc32=1, crc64=4, sha256=0xA }
  encode.maxCompressedLength(input_len: usize) usize
  encode.compress(source: []const u8, target: []u8, options: Options) error{BufferTooSmall}!usize
  decode.decompress(source: []const u8, target: []u8) DecompressError!usize
  Writer.Buffer(comptime dict_len: usize) type
  Writer.init(comptime dict_len: usize, output: *Io.Writer, buffer: *Buffer(dict_len), options) Writer
  Writer.writer; Writer.finish(); Writer.streamAll(...)
  Reader.Buffer(comptime dict_len: usize) type
  Reader.default_dict_len = 8 * 1024 * 1024; Reader.DefaultBuffer
  Reader.init(comptime dict_len: usize, input: *Io.Reader, buffer: *Buffer(dict_len)) Reader
  Reader.reader; Reader.err; Reader.streamAll(...); Reader.streamOne? (name TBD: xz calls its unit a Stream)
```

The LZMA2 core is not public. The exact `Reader` pump method names
(`streamStream` is awkward; zstd uses `streamFrame`, gzip `streamMember`;
suggest `Reader.streamOne` or document that `r.reader` decodes one Stream and
`streamAll` walks) and `Options` fields are the parent's API-sketch calls.
One-shot `decode.decompress` returns the decoded length and decodes one
Stream; a counted variant (brotli's `decompressCounted`) could return
`source_len` if exact trailing handling is wanted.

## 5. Oracle plan — `just xz-oracle`

### 5.1 Flake and script shape

- **`flake.nix`** (`packages` in `perSystem`): add `xz` (the parent edits the
  shared file; this research does not). The devshell already provides
  `python3` (with stdlib `lzma` linked to nixpkgs liblzma 5.8.4) and `go`
  (only if a Go seat is added). Note nixpkgs currently resolves xz 5.8.4,
  which has GHSA-vhhh-g38j-pr8q in the encoder; recommend pinning 5.8.5+
  (or documenting the risk; OQ10). The CLI lives at `xz` on PATH once added.
- **`justfile`**: `xz-oracle` recipe:
  `zig build xz-oracle-harness` then `uv run scripts/xz_oracle.py` (the
  gzip/zlib/zstd/brotli pattern; no Go build unless the optional ulikunitz
  seat is added).
- **`src/xz/oracle.zig`**: a small harness with `encode` and `decode`
  subcommands over `oracle_common.harness_output`/`run_harness` (same shape as
  `src/gzip/oracle.zig`, `src/zstd/oracle.zig`), plus perhaps `decode-cap`
  for `BufferTooSmall`/target cap rows and `decode-dict-cap` to exercise
  `Reader.Buffer(dict_len)` limits.
- **`scripts/xz_oracle.py`**: uses `oracle_common.py`; runs `xz` and
  `python3` via subprocess; asserts headers/structure independently (parse
  Stream Header/Flags/CRC32, Block Header, Index, Footer) rather than trusting
  our encoder.

### 5.2 Oracle rows

**Decode (reference encode → our decode):**

1. **Corpus shapes** (`common.SHAPES` + new shapes: empty, 1 byte,
   `"Hello\nWorld!\n"`, long text, random, repeated, binary-ish) ×
   `xz --format=xz -c` presets `-0`..`-9` × checks
   `none/crc32/crc64/sha256` × `-T1` (and default threading on one row).
   Assert our decoded bytes equal input; for good streams assert our one-shot
   and Reader bytes agree.
2. **Dictionary sizes**: xz `--lzma2=dict=4KiB`, `6KiB`, `64KiB`, `1MiB`,
   `8MiB`, `16MiB` (cap tests: `dict=64MiB` only if oracle memory allows;
   compare against `Reader.Buffer(dict)` refusal: a 64 MiB stream into
   `Buffer(8 MiB)` must return `DictionaryTooLarge`; our harness can expose a
   `decode-dict-cap` command). Check code roundings: `dict=5000` -> 6 KiB,
   `dict=100000` -> 128 KiB.
3. **Structure rows**: `--block-size=64KiB` multi-block; minimum 8-byte block
   header? xz CLI writes 12/20; use fixtures `good-1-block_header-1/2/3.xz`
   for optional size-field combinations; empty zero-block stream; empty
   LZMA2 block (`good-1-lzma2-5.xz`); concatenated streams with same/different
   check types (`cat a.xz b.xz`), padding 4/8 zeros between/after, and
   `good-0catpad-empty.xz`.
4. **LZMA2 chunk/recovery rows**: xz test `good-1-lzma2-1..5.xz`,
   `good-2-lzma2.xz`; generated raw LZMA2 via Python FORMAT_RAW (small
   compressed, uncompressed fallback, empty) if the harness exposes raw;
   `good-1-check-{none,crc32,crc64,sha256}.xz`.
5. **Python `lzma` rows**: `lzma.compress(data, format=FORMAT_XZ, preset=...,
   check=...)` -> our decode, for presets 0/1/3/6/9 and check matrix;
   `lzma.compress(..., filters=[{"id": FILTER_LZMA2, "dict_size": ...,
   "lc": ..., "lp": ..., "pb": ...}])` for property corners (lc=4 lp=0,
   lc=0 lp=4, lc=2 lp=1, pb=0/4) -> our decode; Python decode of our encode
   streams. Use `LZMADecompressor` or CLI for multi-stream/padding checks,
   because `lzma.decompress` has the wrapper quirks in T7.
6. **Corruption battery** (our decoder must reject, assert a specific error
   where possible): truncate a small stream at every byte offset; flip one
   byte in Header Magic, Stream Flags byte0/1 + CRC, Stream Header CRC,
   Block Header size/flags/CRC, Compressed Data, Block Padding, Check bytes
   (for each check type, including `bad-1-check-crc32-2.xz`), Index
   count/record/padding/CRC, Footer CRC/backward size/flags/magic; Stream
   Padding lengths 1/2/3/5; trailing garbage; `bad-1-vli-1/2.xz` (canonical
   VLI and >9-byte VLI must be rejected before compressed data);
   `bad-0-empty-truncated.xz`; all `bad-*.xz`/`bad-*.lzma` fixtures;
   checksum mismatch for none? (none has no check; structural still).
7. **Refusal rows**: BCJ/Delta streams (`xz --x86`, `--arm64`, `--delta=dist=1`,
   `--x86 --lzma2`; fixtures `good-1-arm64-lzma2-1/2.xz`,
   `good-1-delta-lzma2.tiff.xz`, `good-1-3delta-lzma2.xz`,
   `good-1-empty-bcj-lzma2.xz`, `unsupported-filter_flags-1/2/3.xz`) must
   fail `UnsupportedFilter` while xz CLI/Python decode them; unsupported Check
   `unsupported-check.xz` must fail `UnsupportedCheck` (xz CLI warns exit 2,
   Python decodes — assert our named error).
8. **`.lzma` rows (only if a `compress.lzma` namespace lands)**: Python
   FORMAT_ALONE, `xz --format=lzma`, LZMA SDK `examples/a*.lzma` good and
   `bad_*.lzma` bad verdicts; known-size/EOPM matrix; lc/lp/pb range
   divergence (T4); trailing data policy.

**Encode (our encode → references decode):**

1. Every shape × implemented level/preset × check matrix `none/crc32/crc64/
   sha256`: xz CLI `xz -dc` and Python `lzma.decompress` decode byte-exact;
   check our header/block/index/footer fields with the Python parser
   (magic, flags, CRC32s, VLI minimal, unpadded/uncompressed records, block
   padding zero, footer backward size, file size multiple 4).
2. **Size ladder**: 0, 1, 2, 3, 63, 64, 65, 127, 128, 129 KiB, 1 MiB, 2 MiB,
   4 MiB; incompressible random (fallback to uncompressed chunks), highly
   repetitive (long matches/rep codes), text. Assert our `maxCompressedLength`
   holds; sentinel after output untouched; deterministic two runs identical.
3. **Ratio measurement**: on the committed corpus shapes, compare our size to
   `xz -1` (and record `-3`, `-6` for context) at the same input; the class
   band is set after the first measurement and stated in the result; never
   claim byte parity.
4. **Empty input**: ours emits the 32-byte zero-block stream; compare its
   bytes to xz CLI/Python for each check (expect exact equality if we mirror
   their empty stream; otherwise assert structural validity and decode).
5. **Streaming Writer**: drive `Writer` with split writes (1 byte, odd
   boundaries, 64 KiB + 1); decode by xz/Python and our Reader; test
   `finish()` requirement/poison after failure; flush behavior if any.
6. **Round-trip fuzz/oracle targets**: fuzz harness separately; oracle is a
   deterministic matrix.

Reference commands verified here: `xz --check=$c -c FILE > out.xz`;
`xz -dc FILE.xz`; `xz --format=lzma -c FILE`; `xz --lzma2=dict=...`; Python
`lzma.compress(..., format=lzma.FORMAT_XZ, check=..., preset=..., filters=...)`;
`lzma.LZMADecompressor(format=lzma.FORMAT_XZ)` for single-stream / unused_data
checks. (Python's `.flush()` on `LZMADecompressor` does not exist in 3.14; use
`decompress` + `.eof`/`.unused_data`.)

## 6. Fixture inventory

### 6.1 XZ Utils 5.8.4 `tests/files/` (0BSD, 456 KB)

`tests/files/README` (0BSD) describes every vector; `COPYING` confirms
`tests/files` and README are 0BSD. Total 98 files: README + 97 vectors —
22 `good-*.xz`, 3 `good-*.lzma`, 8 `good-*.lz` (lzip, out of scope),
44 `bad-*.xz`, 5 `bad-*.lzma`, 9 `bad-*.lz` (out of scope), 6
`unsupported-*` (5 xz + 1 lzip). Representative coverage (all verified here
with xz CLI and Python):

- **good xz**: `good-0-empty.xz` (32B), `good-0pad-empty.xz` (4B trailing
  padding), `good-0cat-empty.xz`, `good-0catpad-empty.xz`; check matrix
  `good-1-check-{none,crc32,crc64,sha256}.xz` (two uncompressed LZMA2 chunks
  each, 13 bytes); `good-1-block_header-{1,2,3}.xz` (both/compressed-only/
  uncompressed-only size fields; header padding case); `good-2-lzma2.xz`
  (two blocks); `good-1-lzma2-{1,2,3,4,5}.xz` (new props, state reset without
  props, uncompressed then LZMA+props, three chunks with dict reset, empty
  LZMA2 stream); `good-1-3delta-lzma2.xz`, `good-1-delta-lzma2.tiff.xz`,
  `good-1-arm64-lzma2-1/2.xz`, `good-1-empty-bcj-lzma2.xz` (scope-refusal
  vectors — xz/Python decode them).
- **bad xz**: stream header/flags/CRC (`bad-0-header_magic`, `bad-0-footer_magic`,
  `bad-0-empty-truncated`, `bad-0-nonempty_index`, `bad-0-backward_size`,
  `bad-0-index-1`, `bad-0pad-empty`, `bad-0catpad-empty`, `bad-0cat-alone`,
  `bad-0cat-header_magic`, `bad-1-stream_flags-1/2/3`); VLI canonical/width
  (`bad-1-vli-1/2`); block headers/sizes/padding/CRC (`bad-1-block_header-1..6`,
  `bad-2-compressed_data_padding`); index/unpadded/overflow
  (`bad-1-index-huge-uncomp`, `bad-2-index-1..5`, `bad-3-index-uncomp-overflow`);
  checks (`bad-1-check-crc32`, `bad-1-check-crc32-2`, `bad-1-check-crc64`,
  `bad-1-check-sha256`); LZMA2 reset/chunk rules (`bad-1-lzma2-1..11`:
  missing first dict reset; distance past reset; invalid props lc=8; state
  reset without props; no reset; reserved control 0x03; LZMA EOPM; missing
  props; truncated chunk with header size; chunk past block; missing EOPM).
  Every one was rejected by xz CLI (`rc=1`) and Python (`LZMAError`), except
  the named wrapper quirks; see §2.3/T7.
- **unsupported**: `unsupported-check.xz` (reserved check 0x02: xz warns +
  exit 2 + decodes; Python decodes; our decoder should reject
  `UnsupportedCheck`), `unsupported-block_header.xz` (nonzero header
  padding), `unsupported-filter_flags-1/2/3.xz` (unknown filter 0x7F;
  Delta-only chain not allowed as last; two LZMA2 filters not last).
- **lzma**: `good-known_size-with_eopm.lzma` (13B, size=13, EOS),
  `good-known_size-without_eopm.lzma` (13B, no EOS),
  `good-unknown_size-with_eopm.lzma`; `bad-too_big_size-with_eopm.lzma`,
  `bad-too_small_size-without_eopm-{1,2,3}.lzma`,
  `bad-unknown_size-without_eopm.lzma`. All eight `.lzma` vectors decode/
  reject identically in xz CLI and Python.
- **lzip** 17 `.lz` files are out of scope (not xz/LZMA1; no lzip support in
  this package).
- **Vendoring**: 0BSD permits verbatim redistribution; the repo's no-binary
  rule means selected vectors commit as `.base64` text (e.g.
  `src/xz/testdata/<name>.base64`) with attribution in `THIRD_PARTY.md`, or
  the oracle can generate most streams with xz CLI at run time. Recommend
  porting the small hand-built `.xz`/`.lzma` vectors (all except the 51,316-
  byte `good-1-delta-lzma2.tiff.xz` and the 512-byte ARM64 scope-refusal
  files; the TIFF decodes to 929,138 bytes) and keeping the rest in the CLI
  oracle rows;
  the 0BSD license needs no notice, attribution is polite.

### 6.2 LZMA SDK 2015 specification archive `examples/` (public domain)

`examples/a.txt` (327 bytes, known payload) and seven `.lzma` files:
`a.lzma` (117B; default lc=3 lp=0 pb=2, 64 KiB dict), `a_eos.lzma` (122B;
EOS marker), `a_eos_and_size.lzma` (122B; EOS + known size),
`a_lp1_lc2_pb1.lzma` (117B; lc=2 lp=1 pb=1); `bad_corrupted.lzma` (117B),
`bad_eos_incorrect_size.lzma` (122B), `bad_incorrect_size.lzma` (117B,
header says 290 vs real 327). `info.txt` documents each. Public domain; good
vectors for a future `compress.lzma`; also the `LzmaSpec.cpp` reference decoder
(15,997 bytes, public domain) is a readable spec companion. Not needed for
the `.xz`-only scope.

### 6.3 Go `ulikunitz/xz` (BSD-3-Clause)

- `lzma/examples/` mirrors the LZMA SDK set (`a.lzma` 117B, `a_eos.lzma` 122B,
  `a_eos_and_size.lzma` 122B, `a_lp1_lc2_pb1.lzma` 117B, `a.txt` 327B,
  `bad_corrupted.lzma`, `bad_eos_incorrect_size.lzma`,
  `bad_incorrect_size.lzma`), plus `lzma/fox.lzma` (67B, "The quick brown fox
  jumps over the lazy dog.\n").
- Root: `fox.xz` 104B, `fox-check-none.xz` 96B, `testdata/bad_lc_lp.lzma2`
  6 bytes (`e0 00 00 00 00 0d`: chunk header `e0` + usz-1 `0000` +
  csz-1 `0000`, then props `0x0d` = lc=4, lp=1, pb=0, violating
  `lc+lp<=4`; `TestBadLcLpFile`), `testdata/enwik7` 9.5 MB (benchmark text;
  not a unit fixture; do not vendor), and inline hex in `reader_test.go:239`
  (`fd377a585a000000ff12d9410200210128000000e6a011b300`: a 25-byte stream
  whose 12-byte block header has LZMA2 dict property `0x28` = code 40 =
  `lzma.MaxDictCap` = `1<<32 - 1`, then a single `0x00` LZMA2 EOPM; the test
  asserts the default 128 MiB `DictCap` refuses a 4 GiB-1 declaration before
  payload).
- Tests: round-trip and `DictCap`/dictionary-limit tests (`reader_test.go`),
  LZMA2 chunk header tests (`lzma/header2_test.go`), LZMA reader/writer tests,
  `format_test.go` header/footer/index/block-header round trips. License
  BSD-3-Clause; if any test data is ported, attribution in THIRD_PARTY.md
  (Copyright 2014-2022 Ulrich Kunitz). The embedded hex vectors are tiny and
  suitable as extra cases; no golden zstd-like stream table beyond these.
- No `klauspost/compress` or Go std xz/LZMA tests exist (verified).

### 6.4 Hand-composed minimal streams (to seed `golden.zig`, no binary files)

- Empty `.xz` streams, 32 bytes each, all four checks (exact hex in §1.1;
  verified xz CLI/Python produce identical bytes). Includes the Stream
  Header/Footer CRC32 check values: crc32 `0001 6922de36` / footer CRC
  `9042990d`; crc64 `0004 e6d6b446` / `1fb6f37d`; sha256 `000a e1fb0ca1` /
  `189b4b9a`; none `0000 ff12d941` / `06729e7a`.
- `"Hello\nWorld!\n"` uncompressed-chunk stream, 72-104 bytes depending on
  check (§1.1 hex; check values verified against Python CRC32/CRC64 and
  `std.crypto.sha2.Sha256`).
- Empty `.lzma`: 23 bytes
  `5d00008000ffffffffffffffff0083fffbffffc0000000` (props 0x5d = lc3 lp0
  pb2, dict 8 MiB, unknown size, EOS marker); Python `lzma.compress(b'',
  format=FORMAT_ALONE)` and `xz --format=lzma -c </dev/null` produce exactly
  this. Header bytes `5d 00 00 80 00 ff...`.
- LZMA2 raw chunks (§1.2 probes): empty `00`; 1000 incompressible bytes
  `01 03 e7 <bytes> 00`; small compressed `e0 00 11 00 08 5d 00 30 98 88 aa
  02 07 d0 00 00` for `"abcabcabcabcabcabc"` (props 0x5d).
- `.lzma` known/unknown/EOS vectors are in xz `tests/files` and LZMA SDK
  examples (above); no hand-building needed beyond checking header fields.

## 7. Competitor inventory

- **liblzma / xz 5.8.4 (C, 0BSD) — strongest native, both directions.** CLI
  and library; preset 0-9, check matrix, multi-threaded CLI (`-T`), raw
  LZMA1/LZMA2 options. Decoder dispatches CRC32/CRC64 optimized kernels on
  x86 (CLMUL) and ARM64 (`crc32_arm64.h`, `crc64_fast.c`); SHA-256 is its own
  C implementation (`sha256.c`, 0BSD). Encoder fast mode (hc4) / normal
  mode (bt4 optimum) and LZMA2 chunking. Numbers mean: the native ceiling on
  every target; xz CLI is the reference both directions. Caveat: 5.8.4 LZMA2
  encoder bug, fixed 5.8.5 (OQ10). liblzma's LZMA2 decoder checks dict size
  from block header and enforces memlimit; its CLI's default check is CRC64.
- **Python 3.14 `lzma` (stdlib PSF, links liblzma 5.8.4) — oracle, not a
  speed competitor.** `FORMAT_XZ`, `FORMAT_ALONE`, `FORMAT_RAW`; all checks;
  raw LZMA1/LZMA2 filters; useful for both directions and for generating
  property/dict corners. Not a multi-stream/padding conformance oracle (T7),
  and it ignores trailing garbage in `lzma.decompress` (wrapper catches
  LZMAError after results). It also silently decodes `unsupported-check.xz`.
- **Zig 0.17.1 std `xz`/`lzma`/`lzma2` (MIT) — in-tree baseline, not a
  conformance bar.** Decode-only; allocator-based. `xz.Decompress.init(input:
  *Io.Reader, gpa, buffer: []u8)` takes ownership of the caller's reader
  buffer and resizes it; `deinit`/`takeBuffer`; dictionary is “anywhere from
  4K to 4G” dynamically allocated, but the actual implementation doesn't
  enforce it: LZMA2 uses `AccumBuffer` with `memlimit = maxInt(usize)` and
  grows an `ArrayList` of the whole block output; `lzma.Decode.init` allocates
  `Vec2d` literal probabilities with `gpa`; `resetState` reallocates on
  `lc+lp` change. Flaws verified: checksum verification is `// TODO` for
  crc32/crc64/sha256 (our bad-Check byte decoded cleanly); `discard` is
  `@panic("TODO")` in both `xz.Decompress` and `lzma.Decompress`; block
  filter properties are read and ignored (`_ = try input.takeByte()`);
  Index record validation is `// TODO`; only one Stream is decoded and
  trailing bytes/padding are ignored (`concat.xz` output 13 bytes not 26;
  `hello-pad1` and `hello-garbage` both accepted); reserved filter IDs only
  `Unsupported` after parse; check type unsupported error is raised after the
  block is decoded. `std.compress.lzma` (LZMA1 `.lzma` alone) is separate:
  reads the 13-byte header, `Options.unpacked_size` modes
  `read_from_header`/`read_header_but_use_provided`/`use_provided`,
  `allow_incomplete`, `mem_limit`; supports `lc<=8, lp<=4, pb<=4` via
  `Properties.validate`; allocator-based `CircularBuffer`, `Vec2d`. Any
  fleet number from std xz is measured on a decoder that skips data-check
  verification and dict enforcement — record that caveat next to any std row,
  and do not treat std as an oracle. It has no encoder.
- **Go `ulikunitz/xz` (BSD-3-Clause) — Go reference if a Go seat is wanted.**
  Pure Go reader/writer; supports multiple streams/padding (`SingleStream`
  false by default), checks (Go stdlib `hash/crc32` IEEE, `hash/crc64`
  ECMA, `crypto/sha256`), `lzma` subpackage;
  README says it supports xz 1.0.4 without non-LZMA2 filters (BCJ/Delta not
  supported). `ReaderConfig.DictCap` default 128 MiB (`ErrDictSize` if a block
  header declares more; applies to the header-encoded size), `testdata/enwik7`
  benchmarks. Numbers mean: the Go-port baseline, likely far slower than C
  and relevant only if the parent adds a Go arm (klauspost/compress has no
  xz/LZMA; Go std has none). `bad_lc_lp.lzma2` and `lzma/examples` are its
  latest additions; license requires attribution if ported.
- **LZMA SDK / 7-Zip (public domain)** — reference decoder/encoder and spec
  author's implementation; not installed on the box (checked: no 7z/7zz/7za
  binary; `uvx py7zr` was used only to extract the public-domain 7z archives
  for verification). Not a fleet arm.

## 8. Slice plan, independent landings, and open decisions

### 8.1 Slice plan (decoder first, then encoder)

No repo code is written in this research slice. The parent writes the API
README first (README-first rule), then:

1. **D0 — shared CRC32 lift (independent).** Move the raw slice-by-16 CRC-32
   kernel from `src/gzip/crc32.zig` to `src/internal/crc32.zig`; gzip keeps
   its `Checksum`/hook/ISIZE logic and imports the internal kernel; add xz's
   use. Tests: existing gzip crc32 tests plus `std.hash.crc` reference; no
   xz code yet. Can land before or with D3. (CRC64 kernel and SHA-256 wrapper
   can land in `src/xz/` in D3.)
2. **D1 — LZMA core decode (private `src/xz/lzma.zig` + `range.zig`).**
   Range decoder, probability trees, literal/length/distance, 12-state
   machine, reps, error conditions, dictionary-history interface (push
   byte / copy match / peek). Unit tests with raw LZMA2/LZMA1 vectors from
   probes and LZMA spec check values; no container yet. Fuzz unit: random
   bytes to range decoder / symbol loop must terminate with errors.
3. **D2 — LZMA2 chunk layer (`src/xz/lzma2.zig`).** Control bytes, sizes,
   props, reset state machine (liblzma rules), exact sizes, EOPM, dictionary
   reset epochs; tests against raw LZMA2 probes and xz fixtures
   `good-1-lzma2-1..5`, `good-2-lzma2`, `bad-1-lzma2-1..11` (decoded through
   a minimal block harness or directly with a chunk-level test helper).
4. **D3 — `.xz` container decode (`src/xz/frame.zig` / `decode.zig`).**
   VLI, Stream Header/Footer, Block Header parse/CRC, Block Padding, Check
   (CRC32 internal, CRC64, SHA-256), Index hash verification, Stream
   padding/multi-stream walk helper; one-shot `decode.decompress(source,
   target)` using target as history. Golden tests from xz `tests/files`
   good/bad/unsupported subset, hand-composed empty/hello streams, check
   matrix, dict-too-large policy, sentinel overrun tests.
5. **D4 — streaming `Reader` (`src/xz/Reader.zig`).** `Reader.Buffer(dict_len)`
   with ring + 28 KiB probability state, lazy header/block, exact one-Stream
   consumption, `r.err`, `streamAll` walk with Stream Padding, Io lifecycle
   regressions from `src/internal/AGENTS.md`, `DictionaryTooLarge`,
   `StreamTooLong`, zero-byte/empty policy. Fuzz targets (container,
   mutation, differential with xz/Python, layer targets) and oracle script
   decode rows.
6. **E1 — LZMA encoder core (`src/xz/lzma_encode.zig`, `range_encode.zig`,
   match finder).** Range encoder, LZMA symbol emission, hash-chain fast-mode
   parser, properties; validate by wrapping in raw LZMA2 chunks and decoding
   with liblzma (Python `FORMAT_RAW` and/or xz CLI) before the xz container
   is complete; round-trip against our D1.
7. **E2 — LZMA2 + xz container encode (`src/xz/lzma2_encode.zig`,
   `encode.zig`).** 64 KiB chunk strategy, uncompressed fallback, control
   bytes/resets/EOPM, minimal block header, Check CRC64 default/options,
   block padding, Index, Footer; one-shot `encode.compress(source, target,
   options)`, `maxCompressedLength`; empty stream; tests decode by xz CLI,
   Python, our decoder; ratio measurement vs xz -1/-3/-6.
8. **E3 — streaming `Writer` + oracle/bench/fuzz.** `Writer.Buffer(dict_len)`,
   `finish`, poison behavior, split writes, oracle encode rows, `just
   bench` local rows and fleet arms (liblzma/xz CLI, Python lzma, Zig std
   with caveat, optionally Go ulikunitz).

Decoder D1-D3 can share one slice boundary; D4 can follow once the one-shot
tests pass, or be built in parallel with D3's frame helpers. E1 is independent
of D3/D4 (validated through Python/xz raw or once the xz encoder container
exists). D0 is fully independent. The vendored specs are already landed.

### 8.2 Ranked open decisions for the parent (with recommendations)

1. **OQ2 — namespace layering: `compress.xz` only, or public
   `compress.lzma`/`lzma2`?** Recommend `compress.xz` only, with the LZMA1/2
   core private under `src/xz/`. One namespace per codec, one README, one
   oracle; `.lzma` is legacy and adds three size/EOPM modes and the wider
   `lc/lp` decision; raw LZMA2 has no standalone standard container. If Matt
   wants `.lzma`, add `compress.lzma` later over the same core. (This is the
   biggest API-shape fork before the README sketch.)
2. **OQ1/OQ10 — encoder target class and oracle pin.** Recommend first
   seat at `xz -1` class (fast mode, 1 MiB dict, `lc=3 lp=0 pb=2`, hash
   chain/lazy), class pin not byte parity: valid streams + comparable ratio
   measured against `xz -1` on the corpus (record `-3`/`-6` context; parent
   may choose `-3` if one seat should sit closer to the default ratio, same
   parser with 4 MiB dict/depth). The oracle's xz CLI should be >= 5.8.5
   because 5.8.4 has GHSA-vhhh-g38j-pr8q in the LZMA2 encoder; nixpkgs
   currently resolves 5.8.4, and Python's liblzma is also 5.8.4. Decide
   whether to pin a 5.8.5 tarball/overlay in `flake.nix` or accept the
   documented 5.8.4 risk for encode rows (decoder rows unaffected). Add `xz`
   to flake packages.
3. **OQ3 — dictionary buffer type, default, and amplification error.**
   Recommend `Reader.Buffer(comptime dict_len: usize)` (mirroring
   `zstd.Reader.Buffer(window_len)`), `default_dict_len = 8 MiB` (xz -6 /
   liblzma default), `DefaultBuffer = Buffer(8 MiB)`, `Buffer(64 MiB)` for
   xz -9; streams declaring more than `dict_len` fail `DictionaryTooLarge`
   before payload; allow any `dict_len >= 4096` (spec max 4 GiB-1 is the
   format limit, not our default). One-shot `decode.decompress` uses `target`
   as history and needs no ring; 28 KiB probability state on stack (optional
   `decompressBuffered` if wanted). If the parent prefers a comptime log like
   brotli, the parameter can be an encode-log-style enum, but xz's 41 dict
   values include 6/12/24 KiB so a byte length is simpler.
4. **OQ7 — multi-stream/padding/trailing/empty policy.** Recommend: `Reader`
   decodes one Stream exactly and leaves trailing bytes; `Reader.streamAll`
   walks concatenated Streams and 4-byte zero Stream Padding, errors on
   garbage/partial padding via `BadStreamStart`/`BadPadding`/`Truncated`;
   one-shot decodes the first Stream and ignores trailing bytes (or add a
   counted variant if exact boundary needed); empty input `Truncated` for
   one-shot/Reader, and decide `streamAll` zero-byte input (house precedent
   treats as zero streams). Python's `lzma.decompress` is not the oracle for
   this; xz CLI is.
5. **OQ10 — check ID policy.** Recommend `UnsupportedCheck` for any Check ID
   outside {0,1,4,10} at Stream Header (fail closed); all four defined checks
   verified. Note xz CLI warns and decodes unsupported-check with exit 2;
   Python decodes silently; our fixture should assert the error.
6. **OQ4 — LZMA1 raw `.lzma` limits if ever exposed.** Recommend LZMA2
   enforces liblzma's `lc<=4, lp<=4, lc+lp<=4, pb<=4`; if `.lzma` is added,
   choose full spec (`lc` 0..8, `lp` 0..4, `pb` 0..4, up to ~6 MiB probability
   state) or liblzma's narrower range. The LZMA spec prose-vs-pseudocode
   `state > 7` vs `>= 7` is settled by pseudocode/reference (`>= 7`).
7. **OQ5 — range decoder `Corrupted` flag.** Recommend follow spec "must
   ignore" (record as divergence; refuse only the hard first-byte-nonzero
   error and rely on range finish/size/distance/Check); if the parent prefers
   fail-closed on `Code == Range`, record the deviation from the spec's
   compatibility sentence.
8. **OQ8 — LZMA2 chunk spec citation.** Recommend citing `xz-file-format.txt
   §5.3.1` for the filter property and liblzma 5.8.4 `lzma2_decoder.c` /
   `lzma2_encoder.c` for the chunk wire format/reset machine in tests and
   notes, since no vendored spec defines it. If the spec-first rule wants a
   vendored text for chunk headers, the parent would need to approve adding a
   derived extract (none exists officially); do not silently cite the spec
   for rules it does not state.
9. **OQ6 — error taxonomy and one-shot trailing policy.** Recommend the
   named-error set in §4.1 (specific names per corruption class, separate
   metadata checksum errors from `WrongChecksum` block Check), with
   `Reader.Error` = one-shot set minus `BufferTooSmall` plus streaming names;
   parent settles exact spellings in the README.
10. **OQ11 — encoder emission choices (settle in the README).** Recommend:
    default Check CRC64 (matches xz CLI/Python); minimal 12-byte Block Header
    with no Compressed/Uncompressed Size fields (streaming-friendly; optional
    fields accepted on decode); single Block per Stream for the first
    encoder (multi-block input is accepted by the decoder; multi-block output
    is a later option); zero-block 32-byte Stream for empty input (matches
    xz/Python); 64 KiB LZMA2 chunk input cap with uncompressed fallback for
    the first encoder (valid, simple; optimize to 2 MiB chunks later);
    deterministic output; no BCJ/Delta emission.
11. **OQ12 — shared kernel placement.** Recommend lift CRC32 to
    `src/internal/crc32.zig` (second user rule; gzip keeps its container
    `Checksum`); keep CRC64 in `src/xz/crc64.zig` (single user today); use
    `std.crypto.hash.sha2.Sha256` for SHA-256. Confirm in the API sketch
    since D0 touches gzip.
12. **Plan conflict.** Update `docs/slop/plan.md`'s non-goal line for
    xz/lzma if this proceeds (the parent owns that file; not edited here).

## 9. Fast verification cheat-sheet (all commands run here)

```sh
# specs (verification)
sha256sum docs/specs/xz-file-format.txt docs/specs/lzma-specification.txt
# acc324b9... xz-file-format.txt; 6a4d441c... lzma-specification.txt

# xz CLI empty streams and check matrix
for c in none crc32 crc64 sha256; do xz --check=$c -c </dev/null | xxd -p; done
# 32-byte streams: fd377a585a00000{0,1,4,a}...595a

# check values
python3 -c 'import zlib; print(hex(zlib.crc32(b"123456789")))'      # 0xcbf43926
# CRC-64/XZ("123456789") = 0x995dc9bbdf1939fa; empty CRC64 = 0;
# "Hello\nWorld!\n": crc32 0x15a2a343, crc64 0xca963f9d11882eef,
# sha256 8e5935e7e13368cd9688fe8f48a0955293676a021562582c7e848dafe13fb046
zig run crc-probe.zig  # std.hash.crc @"CRC-32/ISO-HDLC", @"CRC-64/XZ"

# xz test corpus verdicts (0BSD)
cd xz-5.8.4/tests/files
xz -dc good-1-lzma2-1.xz >/dev/null; echo rc=$?    # 0 for good-*.xz/lzma
xz -dc bad-1-lzma2-1.xz >/dev/null; echo rc=$?     # 1 for bad-*.xz/lzma
xz -dc unsupported-check.xz >/dev/null; echo rc=$? # 2 warning, decodes

# python lzma check/dict raw probes
python3 - <<'PY'
import lzma
lzma.compress(b"Hello\nWorld!\n", format=lzma.FORMAT_XZ, check=lzma.CHECK_CRC64)
lzma.compress(b"Hello\nWorld!\n", format=lzma.FORMAT_ALONE)  # 37 bytes, unknown size
lzma.LZMACompressor(format=lzma.FORMAT_RAW, filters=[{"id": lzma.FILTER_LZMA2, "dict_size": 4096}])
PY
```

Scratch paths used during research (`/tmp/xz-research-*`, `/tmp/xz-research-probe`,
`/tmp/xz-research-src`, `/tmp/xz-research-verify`) are deleted before the
research hand-off.
