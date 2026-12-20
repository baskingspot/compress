# LZ4 frame format and HC research notes

Research stage of the codec loop for adding the LZ4 frame format and the high
compression (HC) levels to `src/lz4/`. Spec: `docs/specs/lz4-frame-format.md`
(vendored verbatim, version 1.6.5). Every requirement line cites that file and
its heading; the frame document has no numbered sections, so citations name
the heading and subheading (`lz4-frame-format.md, "Data Blocks — Block
Size"`). Where the spec is silent or the references disagree, both sides are
recorded as a decision for the parent; none is silently picked.

## 0. Provenance

- **Spec**: `lz4-frame-format.md` — `doc/lz4_Frame_format.md` from
  `lz4/lz4` at commit `5a6e92db8ba05acf5f5b58c07a26875ec2214fc2`
  ("lz4: a capacity < 1 is rejected in every limited mode", 2026-11-26).
  That is the same commit the sibling block spec was vendored from
  (`docs/specs/lz4-block-format.md`, fetched 2026-11-26), so the two spec
  texts come from one tree snapshot. **447 lines, 15,494 bytes, SHA-256
  `68bbb6301c03ccad61bcef16c999043f35748e7bd533845e3533a3d484bb0d0b`**,
  title line `LZ4 Frame Format Description`, version
  `1.6.5 (19/10/2026)`. Fetched 2026-12-20 from
  `https://raw.githubusercontent.com/lz4/lz4/5a6e92db8ba05acf5f5b58c07a26875ec2214fc2/doc/lz4_Frame_format.md`.
  Reported provenance row for `docs/specs/README.md` (not edited here):
  `| lz4-frame-format.md | https://github.com/lz4/lz4/blob/5a6e92db8ba05acf5f5b58c07a26875ec2214fc2/doc/lz4_Frame_format.md | 2026-12-20 |`
- **Version delta against v1.10.0**: the v1.10.0 tag
  (`ebb370ca83af193212df4dcbadcc5d87bc0de2f0`, 2024-07-21) carries
  `doc/lz4_Frame_format.md` version 1.6.4, 15,086 bytes. Diffing the two:
  exactly two hunks — the version line (1.6.4 → 1.6.5) and the legacy-frame
  Linux-kernel zero end-marker note ("`lz4` accepts it since v1.11.0";
  encoders should not produce it). No frame-format wire rule changed between
  1.6.4 and 1.6.5. The pinned behavioral reference below is v1.10.0, which
  predates that legacy extension; verified on the CLI (a legacy frame
  followed by four zero bytes is accepted by 1.6.5's rule in theory, rejected
  by the 1.10.0 CLI: exit 64, "Corrupted input detected", §4 below).
- **License — the brief's premise corrected.** `lz4/lz4`'s repo `LICENSE`
  says: "all files in the `lib` directory use a BSD 2-Clause license; all
  other files use a GPL-2.0-or-later license, unless explicitly stated
  otherwise." `doc/lz4_Frame_format.md` **explicitly states its own notice**
  at the top: Copyright (c) 2013-2020 Yann Collet; "Permission is granted to
  copy and distribute this document for any purpose and without charge,
  including translations into other languages and incorporation into
  compilations, provided that the copyright notice and this notice are
  preserved, and that any substantive changes or deletions from the original
  are clearly marked. Distribution of this document is unlimited." The
  vendored file is byte-identical (no changes, notice preserved), so it is
  redistributable under that notice. The library code in `lib/` is
  BSD-2-Clause; `programs/` and `tests/` are GPL-2.0-or-later — **do not
  vendor files from `tests/` (including `tests/goldenSamples/skip.bin`)**, use
  the CLI as an external oracle instead.
- **xxHash-32 reference**: `Cyan4973/xxHash` tag v0.8.3
  (`e626a72bc2321cd320e953a0ccf1584cad60f363`), `doc/xxhash_spec.md` 35,240
  bytes, version 0.2.0 (29/06/23). Read for the algorithm; not vendored (only
  the frame spec was in scope).
- **Reference implementations read and run** (every fact below was executed,
  not inferred, unless marked read-only):
  - **lz4/lz4 v1.10.0** (`ebb370ca83af193212df4dcbadcc5d87bc0de2f0`), cloned
    to `/tmp` for this research. Read `lib/lz4.c`, `lib/lz4hc.c`,
    `lib/lz4hc.h`, `lib/lz4frame.c`, `lib/lz4frame.h`, `lib/lz4.h`,
    `programs/lz4cli.c`, `programs/lz4io.c`. License: `lib/` BSD-2-Clause,
    `programs/` GPL-2.0-or-later. Compiled a C probe harness
    (`lz4ref`) from `lz4.c + lz4hc.c + lz4frame.c + xxhash.c` with `-O2`
    (gcc 16.2.0) for frame encode/decode/info, header checksum, block
    fast/HC encode, and HC benchmarks.
  - **lz4 CLI v1.10.0** from nixpkgs (`nixpkgs#lz4` version `"1.10.0"`, src
    rev `v1.10.0`; binary `/nix/store/hf5469lii3dva47zshkjiqziqca1q5v4-lz4-1.10.0/bin/lz4`,
    reports `*** lz4 v1.10.0 64-bit single-thread ***`). Run for every CLI
    behavior below (defaults, levels, `-B`, `-BD`, `-BX`, `--content-size`,
    `--no-frame-crc`, `-D`, `-l`, trailing/skippable/concat). License: the
    CLI program is GPL-2.0-or-later (repository split above); used as an
    external process, nothing vendored.
  - **Python `lz4` 4.4.5** via the repo's uv pin (`uv run --with lz4==4.4.5`,
    CPython 3.14.10 from the flake pin). **Its bundled C library is liblz4
    1.9.4** (`lz4.library_version_string()` = `"1.9.4"`, number `10904`) —
    not 1.10.0. `lz4.frame` is a C extension (`_frame.cpython-314-...so`);
    `lz4.block` likewise. python-lz4 is BSD-3-Clause (project code; the
    bundled liblz4 is BSD-2-Clause). This version skew matters for HC level
    2 and for legacy; §4 and §2.3 record it.
  - **pierrec/lz4 v4.1.34** (Go module cache, BSD-3-Clause), read
    `writer.go`, `reader.go`, `options.go`, `internal/lz4stream/frame.go`,
    `internal/lz4stream/block.go`, `internal/lz4block/block.go`. Built a
    scratch Go frame probe (`go-frame`, same module pin) that encodes with
    the Writer options and decodes with `NewReader`. Also supplies `testdata/`
    goldens (BSD-3-Clause, §7.4).
  - **lz4_flex 0.14.2** (Rust, MIT, cargo registry; its `twox-hash 2.1.5`
    dependency supplies XXH32), read `src/frame/{mod,header,compress,decompress}.rs`
    and `src/block/`. Built a scratch offline Rust frame probe
    (`rust-frame`) over `FrameEncoder`/`FrameDecoder`.
  - **klauspost/compress** local checkout (commit
    `8df4d013ff17ae31f0e013c4e56759037ff775e6`, 2025-04-02, BSD-3-Clause):
    `internal/lz4ref/block.go` is a fast raw-block encoder/decoder only. No
    HC, no frame, and no frame magic anywhere in the tree (grepped for
    `184D2204`/`LZ4 Frame`/`lz4frame`: none). It cannot be a frame or HC
    oracle; its role stays the raw-block seat from `just lz4-oracle`.
  - **Zig 0.17.1 std**: `std.hash.XxHash32` exists and matches the XXH32
    vectors, but see §3.3 for why the codec needs its own kernel.
- Scratch: `/tmp/lz4-frame-research-main/` (C harness and benches, Go/Rust
  probes, generated shapes, cloned source) — deleted before finishing.

## 1. Format summary

Wire-level inventory, from `lz4-frame-format.md` (all numbers little-endian
unless noted; the spec says "Convention is Little endian" explicitly in
`"Legacy frame"` and states little-endian on every multi-byte field except
the content checksum, where it is unstated but every reference emits LE —
§2.3 T5).

### 1.1 General structure (`"General Structure of LZ4 Frame format"`)

```
MagicNb (4) | Frame Descriptor (3..15) | Data Block* | EndMark (4) | Content Checksum (0 or 4)
```

- Magic: 4 bytes LE, value **`0x184D2204`** (bytes `04 22 4d 18`).
- Frame Descriptor: 3 to 15 bytes; combined Magic+Descriptor ("LZ4 Frame
  Header") is **7 to 19 bytes**.
- Data Blocks: zero or more (reference encoders emit zero blocks for empty
  content; a header + EndMark frame is accepted by all five decoders tested).
- EndMark: 32-bit `0x00000000` terminates the flow of blocks.
- Content Checksum: present only when the `C.Checksum` flag is set; 32-bit
  XXH32 of the original (decoded) data, seed zero. The spec calls its usage
  "recommended". "The combined EndMark and Content Checksum fields might
  sometimes be referred to as the LZ4 Frame Footer. Its size varies between
  4 and 8 bytes."
- Frame Concatenation: frames may be appended; each frame has its own flags
  and is independent; "The ability to decode multiple concatenated frames
  within a single stream or file is left outside of this specification."
  The reference CLI decodes all concatenated frames in order.

Minimal empty frame (no checksums, no optional fields), verified accepted by
all five decoders:

```
04 22 4d 18  60 40 82  00 00 00 00       # 11 bytes
magic        FLG BD HC EndMark
```

### 1.2 Frame Descriptor (`"Frame Descriptor"`)

`FLG | BD | (Content Size, 0 or 8) | (Dictionary ID, 0 or 4) | HC`

**FLG byte** (bit 7 highest):

| bits | field | meaning |
|---|---|---|
| 7-6 | Version | must be `01` (`0x40`); any other value cannot be decoded by this version |
| 5 | B.Indep | `1` = independent blocks; `0` = linked blocks (each block depends on previous ones, up to the 64 KB LZ4 window) |
| 4 | B.Checksum | `1` = each data block is followed by a 4-byte XXH32 of the raw (compressed) block |
| 3 | C.Size | `1` = an 8-byte content size field follows BD |
| 2 | C.Checksum | `1` = a 4-byte content checksum follows EndMark |
| 1 | Reserved | must be 0 |
| 0 | DictID | `1` = a 4-byte dictionary ID follows content size (or BD if no content size) |

**BD byte**:

| bits | field | meaning |
|---|---|---|
| 7 | Reserved | must be 0 |
| 6-4 | Block MaxSize | ID 4..7: `4`=64 KB (65,536), `5`=256 KB (262,144), `6`=1 MB (1,048,576), `7`=4 MB (4,194,304); IDs 0..3 are N/A and invalid |
| 3-0 | Reserved | must be 0 |

- Optional fields: **Content Size** (8-byte unsigned LE; "for a maximum of 16 Exabytes" per the spec) comes first, then **Dictionary
  ID** (4 bytes unsigned LE). Verified against `LZ4F_compressBegin_internal`
  (`lz4frame.c:796-804`) and a hand-checked C frame with both fields: FLG
  `0x69` (version+indep+csize+dict), BD `0x40`, content size at bytes 6..13,
  dictID at 14..17, HC at 18.
- **Header checksum (HC)**: one byte; value is the second byte of
  `xxh32()`: `(xxh32() >> 8) & 0xFF`, seed zero, over the **full Frame
  Descriptor including optional fields** (FLG through last optional field),
  magic excluded. Verified on every generated header: descriptor `60 40` →
  `0x82`; `68 40 94 11 00 00 00 00 00 00` → `0x31`; `64 40` → `0xA7`;
  `70 40` → `0xAD`; `69 40 3c 00 00 00 00 00 00 00 34 12 00 00` → `0x0A`.
  The reference implementation is `LZ4F_headerChecksum`
  (`lz4frame.c:349-352`).
- **Reserved bits** ("Value of reserved bits **must** be 0 (zero)") on both
  FLG bit 1 and BD bit 7 and bits 3..0. Reference parser rejects any set
  reserved bit as `ERROR_reservedFlag_set` (`lz4frame.c:1390-1415`).
- **Block Maximum Size** refers to the original (uncompressed) data size
  ("Size here refers to the original (uncompressed) data size"). A decoder
  may refuse to allocate block sizes above any system-specific size; a
  conformant decoder is only able to decode the sizes defined in the spec.
- **Content Size** is informational: "It can be skipped by a decoder, or
  used to validate content correctness." Reference decoder validates it
  (underflow/overflow ends as `ERROR_frameSize_wrong`); all five decoders
  tested reject a mismatch in either direction.
- **Dictionary ID** is optional metadata; "The compressor and the
  decompressor must employ exactly the same dictionary for the data to be
  decodable." Independent blocks: every block is initialized with the same
  dictionary. Linked blocks: the dictionary is used only once, at the
  beginning of the frame. Single Dict-ID field per frame; knowledge of the
  dictionary may be off-band.

### 1.3 Data Blocks (`"Data Blocks"`)

`Block Size (4) | Data (size bytes) | Block Checksum (0 or 4)`

- **Block Size**: 4 bytes LE. Bit 31 (`0x80000000`) set → uncompressed block;
  clear → LZ4-compressed block using `lz4-block-format.md`. Bits 30..0 are
  the byte length of Data; "The size does not include the block checksum if
  present."
- **Block_Size ≤ Block_Maximum_Size**: "shall never be larger than
  Block_Maximum_Size. Such an outcome could potentially happen for
  non-compressible sources. In such a case, such data block **must** be
  passed using uncompressed format." Reference decoder rejects a block header
  size above the declared max for both compressed and uncompressed blocks
  (`lz4frame.c:1746-1752`, `ERROR_maxBlockSize_invalid`), and rejects a
  compressed block whose decoded output exceeds `maxBlockSize` (it calls
  `LZ4_decompress_safe_usingDict` with `maxBlockSize` as dst capacity;
  `lz4frame.c:1855`).
- **`0x00000000` is the EndMark** (not a valid block). **`0x80000000` is a
  valid empty uncompressed block** and does not end a frame; with block
  checksum enabled it is followed by a 4-byte block checksum (verified all
  five decoders accept both the bare block and the checksummed form).
- A block need not be full: uncompressed size may be any size up to the
  block max. For compressed blocks the decoded size may likewise be less
  than the max.
- **Block Checksum** (when `B.Checksum`): 4-byte LE, XXH32 of the **raw
  (undecoded) data block**, seed zero — for a compressed block that is the
  compressed bytes, for an uncompressed block the stored bytes. Verified:
  a frame whose block checksum was computed over the decoded bytes of a
  compressed literal block was rejected by all five; the reference computes
  `XXH32(cSizePtr + BHSize, cSize, 0)` after storing the chosen
  representation (`lz4frame.c:902-905`). It can be cumulative with the
  content checksum. Present even for an empty uncompressed block (checksum
  of empty = `0x02CC5D05` LE).
- Compressed block payloads must obey `lz4-block-format.md` (sequences,
  offset 1..65535, overlap allowed, end-of-block rules).

### 1.4 Content checksum (`"General Structure — Content Checksum"`, `"Frame Descriptor — Content checksum flag"`)

32-bit XXH32 with seed zero over the original decoded bytes of the whole
frame, appended as 4 bytes after EndMark when the flag is set. The spec says
this validates order, full transmission, and encoding/decoding correctness;
its usage is recommended. Endianness is not stated in the paragraph; all
references write/read little-endian (empty content checksum bytes
`05 5d cc 02` = `0x02CC5D05`). Verified: all five decode and verify it;
mismatch is rejected by all five.

### 1.5 Block independence and linked blocks (`"Frame Descriptor — Block Independence flag"`)

- `B.Indep = 1`: every block is independent; no cross-block references.
- `B.Indep = 0`: each block depends on previous ones "up to LZ4 window
  size, which is 64 KB"; decoding must proceed sequentially. Reference
  decoder keeps a dictionary of up to 64 KB of previous output and passes
  it to the block decoder (`lz4frame.c:1810-1915`, `LZ4F_updateDict`).
- Verified with hand-composed frames: a two-block linked frame whose second
  block has 2 literals then offset 66 match 4 into the first 64-byte block
  decodes to `ZZABCDabcde` in all five decoders; the same block in an
  independent frame is rejected by all five. A linked second block with
  offset 65,535 after a 64 KB first block works in all five (max offset is
  65,535; a 64 KB history window suffices).
- Linked vs independent ratio on a 256 KB text shape at 64 KB blocks (C
  1.10.0 `LZ4F_compressFrame`): level 1 independent 149,132 B vs linked
  150,201 B; level 3 122,623 vs 111,184; level 9 119,941 vs 106,953;
  level 12 119,430 vs 106,349. Linked is substantially smaller for HC; at
  fast level 1 it was 0.7% *larger* on this shape (same class of encoder,
  different chunking) — linked is not a guaranteed byte-wise win for every
  input, only a better history window.

### 1.6 Skippable frames (`"Skippable Frames"`)

`Magic (4) | Frame Size (4) | User Data (size bytes)`

- Magic: 4 bytes LE, **`0x184D2A50`..`0x184D2A5F`** (any of the 16 values;
  reference checks `(magic & 0xFFFFFFF0) == 0x184D2A50`).
- Frame Size: 4 bytes LE unsigned 32-bit, the number of User Data bytes,
  excluding magic and size; max 2^32−1.
- User Data: arbitrary; "Data will just be skipped by the decoder."
- Spec discourages starting a frame flow with a skippable frame (recommends
  a zero-byte LZ4 frame first) — recommendation, not a MUST.

### 1.7 Legacy frame (`"Legacy frame"`)

- Magic `0x184C2102` (4 bytes LE). Historical "LZ4Demo" format; "Newer
  compressors should not use this format anymore".
- Fixed 8 MB blocks, fully filled except last, **always compressed** even
  when detrimental, no checksum, little-endian.
- Stream: repeated `[B.CSize 4 bytes LE][CData CSize bytes]`; no EndMark in
  the format. Last block is detected by EOF, a known Frame Magic Number, or
  (Linux Kernel extension, spec 1.6.5) four zero bytes as a block size;
  "`lz4` accepts it since v1.11.0. Encoders should not produce it, since
  older decoders reject it." "Any other value will be interpreted as a block
  size, and trigger an error if it does not fit within acceptable range."
- Tested: CLI 1.10.0 `-l` encodes `02214c18` + blocks; empty legacy frame is
  just the 4-byte magic. CLI 1.10.0, pierrec/lz4 and lz4_flex decode legacy;
  liblz4 LZ4F (C) and Python `lz4.frame` reject the magic
  (`ERROR_frameType_unknown`). CLI 1.10.0 rejects the kernel zero marker
  (appending `00000000` to a legacy frame gives exit 64, corrupted input).
- Scope decision for the parent (§10 D6): recommended out of scope, reject
  with a named `LegacyFrameUnsupported` error (satisfies the Introduction's
  unsupported-parameter error duty); never encode legacy.

### 1.8 Dictionary handling (`"Frame Descriptor — Dictionary ID"`, `"Frame Descriptor — Dictionary ID flag"`)

- If DictID flag set: 4-byte LE unsigned ID is in the descriptor (after
  content size if present). Compressor and decompressor "must employ exactly
  the same dictionary for the data to be decodable." Independent blocks:
  every block starts with the same dictionary; linked blocks: dictionary is
  used once at the start of the frame.
- The Dict-ID is optional metadata; the dictionary may be passed off-band.
  liblz4 `LZ4F_compressFrame_usingCDict` / `LZ4F_decompress_usingDict` take
  raw dictionary bytes. The CLI `-D FILE` uses `LZ4F_createCDict` and **never
  sets the DictID field** (verified: CLI `-D` frame has FLG `0x68`, no
  dictID flag; only the last 64 KB of the dictionary are used via the
  circular buffer logic). `LZ4F_createCDict` takes raw content, capped to the
  window in effect.
- Reference split on a frame that sets the DictID flag when no dictionary is
  supplied: liblz4 (C), Python 1.9.4 and the CLI ignore the ID and decode if
  the blocks do not actually reference the dictionary; pierrec/lz4 and
  lz4_flex reject the frame (`dictionary ID ...` / `DictionaryNotSupported`).
  Tested with a literal-payload frame with `dictID=0xDEADBEEF` and with
  `dictID=0`: liblz4/python/CLI decoded, Go/Rust refused. A frame compressed
  with a dictionary but no DictID flag (CLI `-D`) fails in all decoders
  without the dictionary at block decode time (`ERROR_decompressionFailed`),
  and succeeds in the C decoder with `LZ4F_decompress_usingDict`.

## 2. Requirements matrix

### 2.0 Compliance bar (`"Introduction"`)

- A compliant compressor **must** produce conformant data sets; "It doesn't
  need to support all options though."
- A compliant decompressor **must** be able to decompress at least one
  working set of parameters; **may also ignore checksums**; "Whenever it does
  not support a specific parameter within the compressed stream, it must
  produce a non-ambiguous error code and associated error message explaining
  which parameter is unsupported."

The house posture is stricter than the spec's minimum: full parameter
support for everything we claim, named error per unsupported/malformed
class, checksums verified (fail-closed). Those extra choices are recorded
in §2.3, not attributed to the spec.

### 2.1 Encoder requirements

| # | requirement | cite |
|---|---|---|
| FE1 | Write magic `0x184D2204` as 4 bytes little-endian | `lz4-frame-format.md, "General Structure of LZ4 Frame format — Magic Number"` |
| FE2 | FLG Version bits (7-6) set to `01`; other versions cannot be decoded by this version | `"Frame Descriptor — Version Number"` |
| FE3 | All reserved bits zero: FLG bit 1; BD bit 7 and bits 3..0 | `"Frame Descriptor — Reserved bits"`, FLG/BD tables |
| FE4 | Block Maximum Size ID (BD bits 6..4) is one of 4..7 (64 KB, 256 KB, 1 MB, 4 MB) | `"Frame Descriptor — BD byte"`, `"Frame Descriptor — Block Maximum Size"` |
| FE5 | Set each FLG flag iff the corresponding field/behavior is emitted: B.Indep (bit 5), B.Checksum (4), C.Size (3), C.Checksum (2), DictID (0) | `"Frame Descriptor — FLG byte"` plus each flag paragraph |
| FE6 | Optional fields order and widths: Content Size (8-byte unsigned LE) then Dictionary ID (4-byte unsigned LE), then HC; descriptor 3..15 bytes, header 7..19 | `"Frame Descriptor"`, `"Content Size"`, `"Dictionary ID"` |
| FE7 | Header checksum byte = `(xxh32(descriptor, seed 0) >> 8) & 0xFF` over the full descriptor including optional fields, magic excluded | `"Frame Descriptor — Header Checksum"` |
| FE8 | Each data block starts with 4-byte LE size: bit 31 = 1 uncompressed / 0 LZ4-compressed; bits 30..0 = data byte count, excluding block checksum | `"Data Blocks — Block Size"` |
| FE9 | `Block_Size` must never exceed `Block_Maximum_Size`; a block that would not fit must be passed uncompressed | `"Data Blocks — Block Size"` |
| FE10 | Terminate the block flow with EndMark `0x00000000`; an empty uncompressed block is `0x80000000` and is not an EndMark; block checksum follows even an empty block | `"Data Blocks — Block Size"` |
| FE11 | Compressed block data must conform to the LZ4 block format | `"Data Blocks — Data"`; `lz4-block-format.md` |
| FE12 | When B.Checksum is set, append 4-byte LE XXH32 of the raw (undecoded) data block, seed 0; may be cumulative with content checksum | `"Data Blocks — Block checksum"` |
| FE13 | When C.Checksum is set, append 32-bit XXH32 of the original (decoded) frame content, seed 0, after EndMark; usage recommended | `"General Structure — Content Checksum"`, `"Frame Descriptor — Content checksum flag"` |
| FE14 | Multiple frames may be concatenated; each frame has its own flags and is independent; only sequential order relates them | `"General Structure — Frame Concatenation"` |
| FE15 | If emitting skippable frames: magic in `0x184D2A50..5F` LE, 4-byte LE u32 user-data size, user data | `"Skippable Frames"` |
| FE16 | If a dictionary is used: compressor and decompressor must employ exactly the same dictionary; independent blocks each initialized with it, linked blocks only at frame start; one Dict-ID per frame, optional | `"Frame Descriptor — Dictionary ID"` |
| FE17 | Newer compressors should not use the legacy format; encoders should not emit the Linux-kernel zero end marker | `"Legacy frame"`, `"Version changes — 1.6.5"` |

### 2.2 Decoder requirements

| # | requirement | cite |
|---|---|---|
| FD1 | Accept magic `0x184D2204`; recognize skippable magics `0x184D2A50..0x184D2A5F`; any other magic is unsupported and must produce a non-ambiguous error (legacy magic is documented separately) | `"General Structure — Magic Number"`, `"Skippable Frames — Magic Number"`, `"Introduction"` |
| FD2 | Version bits other than `01` cannot be decoded by this version — error | `"Frame Descriptor — Version Number"`, `"Introduction"` |
| FD3 | Reject non-zero reserved bits in FLG (bit 1) and BD (bit 7, bits 3..0) | `"Frame Descriptor — Reserved bits"` (FLG/BD tables) |
| FD4 | Block MaxSize ID other than 4..7 is unsupported — error; only decode the defined block sizes; a decoder may refuse a system-specific size above its limit but must still decode at least one working set | `"Frame Descriptor — Block Maximum Size"`, `"Introduction"` |
| FD5 | Parse descriptor per flags: FLG, BD, optional 8-byte content size, optional 4-byte dictID, 1-byte HC; header 7..19 bytes; truncated field/header is an error | `"Frame Descriptor"`, `"FLG byte"`, `"Content Size"`, `"Dictionary ID"` |
| FD6 | Verify HC equals `(xxh32(descriptor, seed 0) >> 8) & 0xFF`; a wrong checksum indicates the descriptor is erroneous — reject | `"Frame Descriptor — Header Checksum"` |
| FD7 | Parse Block Size: `0x00000000` = EndMark; `0x80000000` = valid empty uncompressed block (not EndMark); bit 31 selects uncompressed/compressed; other bits are data size excluding block checksum; reject `Block_Size > Block_Maximum_Size`; blocks may be smaller than max | `"Data Blocks — Block Size"`, `"Data Blocks — Data"` |
| FD8 | Decode compressed blocks per the LZ4 block format; reject malformed/overrunning data; decoded output of a block is at most Block_Maximum_Size | `"Data Blocks — Data"`, `"Frame Descriptor — Block Maximum Size"`, `lz4-block-format.md` |
| FD9 | Linked blocks (B.Indep=0): each block depends on previous ones up to the 64 KB LZ4 window; decode in sequence; matches may reference previous frame output (or the frame-start dictionary) within that window | `"Frame Descriptor — Block Independence flag"`, `"Frame Descriptor — Dictionary ID"` |
| FD10 | When B.Checksum is set, read a 4-byte LE checksum after every data block (including an empty one) and verify it against XXH32 of the raw (undecoded) block bytes, seed 0 | `"Data Blocks — Block checksum"`, `"Data Blocks — Block Size"` |
| FD11 | When C.Checksum is set, read a 4-byte checksum after EndMark and verify XXH32 of the full decoded content, seed 0; spec permits ignoring checksums, references verify by default | `"General Structure — Content Checksum"`, `"Frame Descriptor — Content checksum flag"`, `"Introduction"` |
| FD12 | When C.Size is set, read the 8-byte unsigned LE content size; informational ("can be skipped by a decoder, or used to validate content correctness"); value 0 is valid for empty content; references reject a mismatch in either direction | `"Frame Descriptor — Content Size"`, `"Frame Descriptor — Content Size flag"` |
| FD13 | Frame ends after EndMark plus optional content checksum; bytes after the frame are not part of it; concatenated-frame decoding is left outside the spec and must follow the chosen policy | `"General Structure — EndMark"`, `"Content Checksum"`, `"Frame Concatenation"` |
| FD14 | Skippable frames: accept all 16 magics; read 4-byte LE u32 size; skip exactly that many user data bytes without treating them as frame data; a truncated skippable frame should fail closed (spec silent on truncation; references split) | `"Skippable Frames"`, `"Introduction"` |
| FD15 | If DictID flag is set, read the 4-byte LE ID; if decoding requires a dictionary, compressor and decompressor must use the same dictionary; ID may be absent/off-band; at most one per frame | `"Frame Descriptor — Dictionary ID"` |
| FD16 | Every unsupported parameter (dictionary absent, legacy unsupported, block size over limit, etc.) produces a non-ambiguous error naming the unsupported feature | `"Introduction"` |

### 2.3 Spec silences and reference divergences (T rows)

| # | issue | spec | references (measured) |
|---|---|---|---|
| T1 | Content checksum byte order | paragraph omits endianness; only block checksum/size/magic say little-endian | all five write/read 4-byte LE (empty → `05 5d cc 02`); every header/footer emitted matches LE. Decision: LE. |
| T2 | Checksum verification is optional | Introduction: "It may also ignore checksums"; FE7 header says wrong checksum indicates error | all five verify header/block/content checksums by default; liblz4 exposes `LZ4F_decompressOptions_t.skipChecksums`, CLI/Go/Rust/Python have no skip surface in the tested APIs. Decision: verify fail-closed, no skip option. |
| T3 | Content Size validation | "can be skipped ... or used to validate"; no MUST | all five reject mismatches in both directions (liblz4 `ERROR_frameSize_wrong`; Go `content size mismatch`; Rust `ContentLengthError`). Decision: validate; 0 is valid. |
| T4 | What a decoder does with a DictID frame and no dictionary | Dict-ID "offered as a way to help the decoder determine which dictionary"; no duty to reject unknown ID | liblz4/Python/CLI ignore dictID and decode frames that do not reference it; Go/Rust reject any dictID frame. Decision: recommend reject mid-block failure vs named `DictionaryRequired` (OQ/§10 D5). |
| T5 | Multi-frame, trailing bytes, skippable-only flows | concatenated decoding "left outside of this specification" | Python `lz4.frame.decompress` and liblz4 `LZ4F_decompress` decode one frame and report consumed bytes (Python `return_bytes_read=True`; C consumes through frame footer, leaves rest); CLI decodes all concatenated frames; Go reader decodes all frames until EOF and errors on trailing garbage; Rust `read_to_end` stops after the first frame and ignores trailing bytes; CLI errors on trailing garbage/zeros after decoding data (exit 1); Go errors (`bad magic`); skippable-only: Python/C/CLI accept empty consumed skippable, CLI skips leading skippable to next frame, Rust `FrameDecoder` surfaces `SkippableFrame(len)` as an error; Go skips skippable transparently. Decision required (§10 D4). |
| T6 | Truncation strictness | no explicit "must error on EOF" sentence, but Introduction requires unambiguous unsupported/error behavior | strict: Python, liblz4 (hint != 0 ⇒ incomplete), CLI (`Error 68 Unfinished stream`), Go (`unexpected EOF`); lz4_flex is lax at block-header/endmark boundaries: accepts truncated after header (0 bytes), truncated inside block header (0 bytes), missing endmark (returns decoded bytes), but rejects missing content/block checksum and truncated block data; CLI silently accepts a skippable frame whose declared size overruns the input (exit 0). Decision: fail closed. |
| T7 | Skippable magic range | 50..5F only | Go pierrec bug: `m>>8 == frameSkipMagic>>8` accepts any `0x184D2Axx` (e.g. `0x184D2A60 + frame` decoded OK in Go pod while C/Python/CLI/Rust rejected); ours must mask `& 0xFFFFFFF0`. |
| T8 | Frame level 2 / HC version skew | not in frame spec | liblz4 1.9.4 (`python lz4 4.4.5`) has `LZ4HC_CLEVEL_MIN=3`, so frame level 2 selects the fast path (byte-identical to level 1); liblz4 1.10.0 has `LZ4HC_CLEVEL_MIN=2` and level 2 selects `lz4mid` (block size 33,954 vs 38,021 on the text shape; C `LZ4_compress_HC(1)` and `(2)` both equal lz4mid). Levels 1 and 3-12 produce byte-identical frames between 1.9.4 and 1.10.0. |
| T9 | One-shot encoder quirks | not in spec | liblz4 `LZ4F_compressFrame`: if nonzero contentSize requested, overwrites with actual srcSize (`lz4frame.c:445-446`); blockSizeID reduced via `LZ4F_optimalBSID` to the smallest standard size fitting srcSize (180 KB with requested 7 → declares 5/256 KB); if srcSize ≤ blockSize, forces independent (`lz4frame.c:448-451`); contentSize==0 means "omit flag" (cannot emit flag with value 0). Python default `store_size=True` behaves the same (empty input frame omits flag). CLI default block size request is 7 but one-shot files reduce via optimalBSID; a 5 MB streamed file declared BD 7 (4 MB) with 4 MB blocks. Also CLI `--fast[=N]` sets `cLevel=-N`, and `LZ4F_compressBlock` computes acceleration `-level + 1`, so `--fast=1` matches `LZ4_compress_fast` acceleration 2 (verified hashes: 39,241 bytes; acceleration 1 is 38,006). |
| T10 | Legacy kernel zero marker | 1.6.5 notes Linux kernel ends legacy frames on zero block size; `lz4` accepts since v1.11.0; older decoders reject | pinned CLI 1.10.0 rejects a legacy frame + four zero bytes (exit 64); spec version vendored is 1.6.5 ahead of pinned reference v1.10.0. |

## 3. XXH32

### 3.1 Algorithm (`Cyan4973/xxHash v0.8.3 doc/xxhash_spec.md` 0.2.0)

32-bit modular arithmetic; five primes `PRIME32_1 = 0x9E3779B1`,
`PRIME32_2 = 0x85EBCA77`, `PRIME32_3 = 0xC2B2AE3D`, `PRIME32_4 = 0x27D4EB2F`,
`PRIME32_5 = 0x165667B1`. Four accumulators initialized (seed s):
`acc1=s+P1+P2`, `acc2=s+P2`, `acc3=s`, `acc4=s-P1` (all mod 2^32).
Stripes of 16 bytes = 4 little-endian u32 lanes; each round:
`acc = rotl32(acc + lane*P2, 13) * P1`. Merge:
`rotl32(acc1,1)+rotl32(acc2,7)+rotl32(acc3,12)+rotl32(acc4,18)`.
For input < 16 bytes: `acc = seed + P5`. Then `acc += (u32)inputLength`
(lower 32 bits; >4 GiB wraps). Remaining 4-byte lanes:
`acc = rotl32(acc + lane*P3, 17) * P4`; remaining bytes:
`acc = rotl32(acc + byte*P5, 11) * P1`. Avalanche:
`acc ^= acc >> 15; acc *= P2; acc ^= acc >> 13; acc *= P3; acc ^= acc >> 16`.

### 3.2 Reference vectors (all verified against C `XXH32(..., seed)` and Python implementation)

| input | seed | XXH32 |
|---|---|---|
| `""` | 0 | `0x02CC5D05` |
| `"a"` | 0 | `0x550D7456` |
| `"abc"` | 0 | `0x32D153FF` |
| `"Nobody inspects the spammish repetition"` | 0 | `0xE2293B2F` |
| `"abc"` | `0x12345678` | `0x11364062` |

Frame-derived vectors: `xxh32(60 40) >> 8 = 0x82`; `xxh32(64 40) >> 8 = 0xA7`;
`xxh32(70 40) >> 8 = 0xAD`; `xxh32(68 40 0b 00 00 00 00 00 00 00) >> 8 = 0x58`;
header checksum of FLG `0x69`, BD `0x40`, size 60, dictID 4660 = `0x0A`.
Chunked vs one-shot checked across lengths 0..64/255/256/1024/4096/65535 and
seeds {0, 1, 0x12345678} in Python against C (0 mismatches).

### 3.3 Where the kernel lives and what std has

- Kernel: **`src/lz4/xxh32.zig`**, private to the lz4 codec (not
  `src/internal/`): zstd's `xxh64.zig` is a different algorithm and no
  second codec needs XXH32. Shape modeled on `src/zstd/xxh64.zig`:
  one-shot `hash(seed: u32, bytes: []const u8) u32` and an incremental
  `State` (`init(seed)`, `update(bytes)`, `final()`) for the content
  checksum; block checksum uses one-shot over the raw block; header
  checksum one-shot over ≤15 descriptor bytes. Running byte count is
  `u64`, truncated to `u32` at final (`@truncate`), never `@intCast`;
  buffered tail copies go through `fastmem` (no `@memcpy` in repo source).
  Vectorizing the four accumulator lanes is a later perf option, same
  shape as zstd's XXH64 vector path.
- Zig 0.17.1 `std.hash.XxHash32` (`/nix/store/.../std/hash/xxhash.zig:241`)
  produces the correct vectors (verified: empty, `"a"`, `"abc"`, the
  spammish sentence, chunked, seeded). **But** its state stores
  `byte_count: usize` and `finalize` does `@as(u32, @intCast(byte_count))`
  (`xxhash.zig:246,351-353`): a streaming frame with >4 GiB of content and
  a content checksum panics in safe builds on 64-bit (and wraps on 32-bit)
  instead of adding the low 32 bits as XXH32 specifies. It also uses
  `@memcpy` internally. Use it only as the test differential oracle, not
  on the codec path; a `probe32.zig`-style 32-bit gate (zstd precedent)
  should cover the u64 counter wrap if the parent wants the large-stream
  proof.

## 4. HC (high compression) levels

### 4.1 The two liblz4 level scales (v1.10.0)

`lz4hc.h:47-50`: `LZ4HC_CLEVEL_MIN 2`, `DEFAULT 9`, `OPT_MIN 10`, `MAX 12`.
`lz4hc.c:92-106` `k_clTable`:

| level | strategy | nbSearches | targetLength | notes |
|---|---|---|---|---|
| 0 | (mapped) | — | — | `LZ4HC_getCLevelParams` maps <1 to DEFAULT 9; in `LZ4_compress_HC(0)` output equals level 9 |
| 1 | lz4mid | 2 | 16 | unused slot in table, but `LZ4_compress_HC(1)` uses it (lz4mid); `LZ4F_compressFrame(level<2)` uses fast instead |
| 2 | lz4mid | 2 | 16 | frame level 2 uses lz4mid in 1.10.0; `LZ4HC_CLEVEL_MIN` |
| 3 | lz4hc (hash chain) | 4 | 16 | patternAnalysis off (`maxNbAttempts > 128` false) |
| 4 | lz4hc | 8 | 16 | |
| 5 | lz4hc | 16 | 16 | |
| 6 | lz4hc | 32 | 16 | |
| 7 | lz4hc | 64 | 16 | |
| 8 | lz4hc | 128 | 16 | |
| 9 | lz4hc | 256 | 16 | patternAnalysis on (level 9+); the default |
| 10 | lz4opt | 96 | 64 | optimal parser, `fullUpdate=false` |
| 11 | lz4opt | 512 | 128 | `fullUpdate=false` |
| 12 | lz4opt | 16384 | 4096 | `fullUpdate=true` ("ultra") |

Version delta: liblz4 1.9.4 (bundled in Python `lz4` 4.4.5) had
`clTable[1] = clTable[2] = {lz4hc, 2, 16}` (hash chain with 2 attempts) and
`LZ4HC_CLEVEL_MIN = 3`; levels 3..12 were the same algorithms/parameters
(byte-identical outputs verified across five 64 KB shapes, all levels
3..12). `lz4frame.c` selects HC when `compressionLevel >= LZ4HC_CLEVEL_MIN`
(so 1.9.4 frame levels 0-2 used fast; 1.10.0 frame levels 0-1 fast, 2
lz4mid). CLI `-1` = fast, `-2` = lz4mid in 1.10.0, `-3..-9` chain,
`-10..-12` optimal; CLI `--fast[=N]` maps to negative levels with the
+1 acceleration quirk (T9).

### 4.2 lz4mid (levels 1/2 in 1.10.0; `lz4hc.c:141-151, 406-780`)

- Uses the same 128 KiB hash table region split into two 16,384-entry `u32`
  tables: hash4 (4-byte `v * 2654435761 >> (32-14)`) and hash8 (lower 56
  bits of an LE u64 shifted then multiplied by `58295818150454627`, `>> 50`).
- Per position: check the 8-byte hash candidate first; if it fails, check
  the 4-byte candidate; on a 4-byte match also test the 8-byte table at
  `ip+1` and take it if longer. Extend forward with `LZ4_count`; catch back
  while previous bytes match and distance permits; then encode one sequence
  and fill table positions at `ip+1, ip+2` before and around the match end
  (`ip-5, ip-3, ip-2, ip-1`). No chain table, no lazy/optimal pass; skips
  `1 + ((ip-anchor) >> 9)` on mismatch. `nbSearches`/`targetLength` are
  unused for this strategy.
- Measured: ~11% smaller than fast on the text/code shapes at ~2x the cost
  (≈400-640 MB/s vs 918-1105 MB/s on the local box).

### 4.3 Hash chain (levels 3-9; `lz4hc.c:120-122, 781-1363`)

- State (`LZ4HC_CCtx_internal`, `lz4hc.h:222-255`): `hashTable[32768]` u32
  (LZ4HC_HASH_LOG = 15, 128 KiB), `chainTable[65536]` u16 (dictionary log
  16, 128 KiB), plus prefix pointers and indices; total `LZ4_streamHC_t`
  = **262,200 bytes** (`LZ4_STREAMHC_MINSIZE`; verified by
  `LZ4_sizeofStateHC()`; the fast `LZ4_stream_t` is **16,416 bytes**).
- Hash: 4-byte LE `read32`, `((v * 2654435761) >> (32 - 15))`.
- `LZ4HC_Insert(hc4, ip)` walks `nextToUpdate` up to `ip` (exclusive),
  for each index `idx`: `delta = idx - hashTable[h]` (clamped to
  `LZ4_DISTANCE_MAX` 65535), `chainTable[idx & 0xFFFF] = delta`,
  `hashTable[h] = idx`. Chains are delta-coded modulo 64 K positions.
- `LZ4HC_InsertAndGetWiderMatch` walks the chain up to `nbSearches`
  candidates from `hashTable[hashPtr(ip)]`, bounded by `lowestMatchIndex`
  (`lowLimit` within the window, else `ipIndex - 65535`). Each candidate
  checks 4 bytes, then extends with `LZ4_count`, can extend backward
  (`LZ4HC_countBack`) when searching a wider match from an earlier start,
  and can cross a prefix/external-dict boundary. `chainSwap` (used by the
  optimal parser, not hash chain) skips forward in the chain when equal
  matches exist. `patternAnalysis` (on for `maxNbAttempts > 128`, i.e.
  level 9 and always in the optimal parser) detects 1/2/4-byte repeating
  patterns and rotates the pattern to jump chains.
- `LZ4HC_compress_hashChain`: at each `ip`, find best match `m1`; search
  for a wider match starting at `ip + m1.len - 2` (`m2`, low limit `ip`),
  and at `ip + m2.len - 3` (`m3`, low limit `start2`). If `m2` is not
  longer, emit `m1`; if `m3` is not longer, emit `m1` then `m2`; otherwise
  split/trim overlaps when starts fall inside current matches (using
  `OPTIMAL_ML = (ML_MASK-1)+MINMATCH = 18`), emitting `m1` and rotating
  (`m2→m1`, `m3→m2`). All encodes go through `LZ4HC_encodeSequence`
  (`lz4hc.c:268`), the same token/extension/offset/last-literals emitter
  as lz4mid/optimal, enforcing the 12-byte match-start and 5-literal
  tail margins.
- Determinism: the chain walk, tie-breaking (`matchLength > longest`),
  pattern analysis, and lazy lookahead are fully deterministic, so a
  faithful port is byte-identical to `LZ4_compress_HC` at levels 3-9.

### 4.4 Optimal parser (levels 10-12; `lz4hc.c:1768-2125`)

- DP array: `LZ4HC_optimal_t opt[LZ4_OPT_NUM + TRAILING_LITERALS]`, where
  `LZ4_OPT_NUM = 1<<12 = 4096`, `TRAILING_LITERALS = 3`, each entry
  `{ price, off, mlen, litlen }` (4 ints = 16 bytes) ⇒ **65,584 bytes**
  (heap-allocated by default in C via `LZ4HC_HEAPMODE=1`; stack when 0).
- Price model in bytes (`lz4hc.c:1778-1798`):
  `literalsPrice(l) = l` plus `1 + (l-15)/255` when `l >= 15`;
  `sequencePrice(l, m) = 3 + literalsPrice(l) + (m >= 19 ? 1 + (m-19)/255 : 0)`
  (1 token + 2 offset bytes + extensions + literals).
- At `ip`, `LZ4HC_FindLongerMatch(..., minLen, nbSearches, patternAnalysis=1,
  chainSwap=1)` finds the best match; if `firstMatch.len > sufficient_len`
  (`targetLength`: 64 / 128 / 4096-clamped-4095 for 10/11/12) it encodes
  immediately. Otherwise initializes prices for literal-only positions
  0..MINMATCH-1, match lengths `MINMATCH..matchML`, and 3 trailing literal
  positions; then scans `cur = 1 .. last_match_pos`:
  - at level 12 (`fullUpdate = cLevel >= 12`), searches every useful
    position (`minLen = MINMATCH-1`, skip if `opt[cur+1].price <=
    opt[cur].price && opt[cur+MINMATCH].price < opt[cur].price + 3`);
  - at levels 10/11 (`fullUpdate=false`), searches only positions where
    the current price is rising (`opt[cur+1].price > opt[cur].price`) and
    only asks for matches longer than `last_match_pos - cur`;
  - updates literal prices for `cur+1..cur+MINMATCH-1` and match prices
    for `cur+MINMATCH..cur+matchML`; takes a match of sufficient length
    immediately;
  - backtracks the chosen sequence list from `last_match_pos` and emits
    through `LZ4HC_encodeSequence`.
- `favorDecSpeed` (CLI `--favor-decSpeed`, `LZ4F_preferences_t`): levels
  10-12 only; `FindLongerMatch` shortens matches in 19..36 to 18 and the
  DP accepts equal-cost matches (`price <= opt[pos].price - 1`).
- The entire DP order and tie-breaking is deterministic; byte parity is
  feasible but this is the most code and the least ratio gain (§4.6).

### 4.5 Interaction with the frame format and linked blocks

- Frame block compression (`LZ4F_makeBlock`, `lz4frame.c:883-909`): call
  the compressor with destination capacity `srcSize - 1`; if it returns 0
  or compressed size >= srcSize, store the block **uncompressed** (`size |
  0x80000000`) and copy the raw bytes. Thus a frame block never exceeds
  Block_Maximum_Size, and a compressed frame block is always strictly
  smaller than the source block. (Our encoder should adopt the same rule;
  storing uncompressed whenever compression does not shrink is the
  reference convention and satisfies FE9, though the spec only mandates it
  when the block would exceed the max.)
- `LZ4F_selectCompression` (`lz4frame.c:952-963`): level < 2 → fast path;
  ≥ 2 → HC path. Block-independent mode resets the compression stream per
  block (`LZ4_compress_HC_extStateHC_fastReset`); block-linked mode keeps
  one stream across blocks (`LZ4_compress_HC_continue`, `LZ4F_initStream`
  once at frame begin). For linked frames the library saves the last 64 KB
  dictionary between update calls (`LZ4_saveDictHC`) so previous input need
  not stay resident.
- Frame linked output is **not** equal to `LZ4_compress_HC` per chunk
  (verified: C linked 256 KB frame blocks differ from per-chunk
  block-HC; independent frame blocks are equal to per-chunk block-HC at
  every level 2-12). Linked HC block 2 depends on the streaming HC state's
  dictionary insertion order, so matching it byte-for-byte requires porting
  `LZ4_compress_HC_continue`/`LZ4_compress_fast_continue` context state,
  not just the one-shot algorithm.
- Reference decode buffers for sizing: `LZ4F_compressBegin` requires linked
  past history up to 64 KB (autoflush) or `maxBlockSize + 128 KB`
  (streaming); decoder allocates `tmpIn = maxBlockSize + 4` (compressed
  block + checksum) and `tmpOutBuffer = maxBlockSize + (linked ? 128 KB :
  0)` (`lz4frame.c:1660-1670`). lz4_flex uses `maxBlockSize*2 + 64 KB` for
  linked decode and `maxBlockSize` for independent.

### 4.6 Byte-parity feasibility (measured, liblz4 1.9.4 vs 1.10.0 vs frames)

- `LZ4_compress_HC(level)` block output across five 64 KB shapes: levels
  3..12 are **byte-identical** between Python's bundled 1.9.4 and C 1.10.0;
  levels 1/2 differ (1.9.4: hash chain with 2 searches; 1.10.0: lz4mid).
  `LZ4_compress_HC(1)` and `(2)` both equal lz4mid output in 1.10.0.
- Whole-frame byte equality: with matching preferences (block size 4 =
  64 KB, independent, no checksums, no content size), C 1.10.0
  `LZ4F_compressFrame` and Python 1.9.4 `lz4.frame.compress` produce
  **identical bytes for levels 1 and 3..12** on the text and code 64 KB
  shapes; level 2 differs (1.9.4 fast-frame bytes = its level 1; 1.10.0
  lz4mid, e.g. 33,954 vs 38,021 bytes).
- `LZ4F_compressFrame` (1.10.0) on a single 64 KB input at level 4/9/12
  produced blocks byte-equal to `LZ4_compress_HC`; C 256 KB independent
  frames produced per-chunk blocks byte-equal to per-chunk
  `LZ4_compress_HC` for every chunk (level 9). C 256 KB linked frames did
  not. C frame level 1 uses fast (block equal to `LZ4_compress_fast` accel
  1), **not** `LZ4_compress_HC(1)` (lz4mid).
- Therefore:
  - levels 2..12 byte parity with liblz4 v1.10.0 `LZ4_compress_HC` on
    one-shot blocks and independent frame blocks is feasible with a
    faithful port of the three strategies; pin the reference to 1.10.0
    (Python 1.9.4 agrees on 3..12 but not level 2).
  - level 1 parity with liblz4 frame fast is a different question: our
    existing block encoder follows pierrec/lz4's fast finder and is
    explicitly not byte-parity with any reference (README "Encoder
    output"); on the text shape our output is 37,339 B vs liblz4 fast
    38,006 B. Keep level 1 as class parity unless the parent asks for a
    second liblz4-fast port.
  - linked block parity needs the streaming continue-state port; plan it
    as interop/round-trip first, parity optional later.

### 4.7 Buffer sizes for our design

- Fast block tables (existing `src/lz4/encode.zig`): 65,536 × u16
  `HashTable` = 131,072 B + 2,048 × u32 occupancy = 8,192 B ⇒ 139,264 B
  on stack per call.
- liblz4 fast state: `LZ4_stream_t` = 16,416 B.
- HC state: **262,200 B** (`LZ4_streamHC_t`; 128 KiB hash + 128 KiB chain
  + fields), same for levels 2-12.
- Optimal parser scratch (levels 10-12): **65,584 B**; lz4mid/hash chain do
  not need it.
- If all strategies share an `encode.Buffer`/Writer state region, worst
  case is about 467,048 B (139,264 + 262,200 + 65,584), or ~330 KiB if the
  fast tables and HC/opt are unioned/freed between levels; no level uses
  fast tables and HC state simultaneously. One-shot `encode.compress` can
  put the chosen level's scratch on the stack (~330 KiB, smaller than
  zstd's 1.5 MiB one-shot precedent) or take an optional caller
  `Buffer`/`compressBuffered` like zstd. The frame `Writer` needs the HC
  state to persist only for linked blocks (independent resets per block).

### 4.8 Local measurements (aarch64 Linux, Neoverse-V3, 2026-12-20; not claims)

Method: C liblz4 1.10.0 compiled `-O2` (gcc 16.2.0); block encode timed in
a loop until ≥0.15 s per cell (mean). Shapes are 65,536 B: text = repo docs
concatenated, code = repo `.zig` sources concatenated, mixed = text/random
alternating chunks, rle = all `'A'`, random = seeded bytes. Our encoder row
is a scratch Zig ReleaseFast build of the current `encode.zig`, best of
5,000 iterations (different compiler/statistic — compare ratio, not speed
directly).

Text 64 KB:

| level | bytes | in/out | MB/s |
|---|---:|---:|---:|
| liblz4 fast (frame 1) | 38,006 | 1.72 | 918 |
| ours fast (`compressBlock`) | 37,339 | 1.76 | 552* |
| 2 lz4mid | 33,939 | 1.93 | 405 |
| 3 chain 4 | 31,259 | 2.10 | 152 |
| 4 chain 8 | 30,826 | 2.13 | 123 |
| 5 chain 16 | 30,660 | 2.14 | 101 |
| 6 chain 32 | 30,603 | 2.14 | 89 |
| 7 chain 64 | 30,583 | 2.14 | 82 |
| 8 chain 128 | 30,561 | 2.14 | 78 |
| 9 chain 256 | 30,561 | 2.14 | 75 |
| 10 opt 96 | 30,470 | 2.15 | 41 |
| 11 opt 512 | 30,432 | 2.15 | 36 |
| 12 opt 16384 | 30,428 | 2.15 | 30 |

Code 64 KB:

| level | bytes | in/out | MB/s |
|---|---:|---:|---:|
| liblz4 fast | 29,098 | 2.25 | 1105 |
| ours fast | 27,691 | 2.37 | 769* |
| 2 lz4mid | 25,020 | 2.62 | 635 (629-642) |
| 3 chain 4 | 22,639 | 2.90 | 151-196 |
| 4 chain 8 | 22,304 | 2.94 | 164 |
| 5 chain 16 | 22,137 | 2.96 | 132 |
| 6 chain 32 | 22,056 | 2.97 | 111 |
| 7 chain 64 | 22,042 | 2.97 | 96 |
| 8 chain 128 | 22,013 | 2.98 | 86 |
| 9 chain 256 | 22,007 | 2.98 | 72 |
| 10 opt 96 | 21,908 | 2.99 | 37 |
| 11 opt 512 | 21,852 | 3.00 | 23-37 (noisy) |
| 12 opt 16384 | 21,850 | 3.00 | 26 |

Mixed 64 KB: fast 56,694 B / 2086 MB/s; level 2 55,465 / 776; level 3
54,717 / 117; level 6 54,598 / 100; level 9 54,587 / 98; level 12 54,550 /
59. RLE 64 KB: every level 267 B; fast 12.8 GB/s, HC ~8-10 GB/s. Random
64 KB: fast 65,794 B @19.9 GB/s, level 2 65,794 @7.9 GB/s, HC levels 3-12
65,793 B @~104-106 MB/s (chain walk over collisions costs ~190× vs fast
on incompressible data; the frame encoder still tries compression before
storing uncompressed).

256 KB text frame sizes at 64 KB blocks (C `LZ4F_compressFrame`):
independent/linked: level 1 149,132 / 150,201; level 3 122,623 / 111,184;
level 9 119,941 / 106,953; level 12 119,430 / 106,349.

Reading these numbers for the recommendation: level 3 is the big HC win
(≈18% smaller than fast on text, ≈22% on code) for ~6× the fast time; the
ladder 4→9 buys another ~2.3% at up to ~2× more time than level 3; the
optimal parser 10→12 buys only ~0.3-0.6% beyond level 9 at ~2.5× level 9's
time (though it is the ratio ceiling). lz4mid (level 2) is a cheap 11-14%
win at ~2× fast. Our own fast encoder is already in the reference fast
ratio class, so the HC gain relative to it is slightly smaller than vs
liblz4 fast on these shapes.

## 5. API sketch proposal (text; parent/Matt to settle in README)

House constraints from `AGENTS.md`: the barrel `compress.lz4` exposes
exactly `{Reader, Writer, encode, decode}` (existing root already exports
`encode`/`decode`; add `Writer`/`Reader`); lowest primitive first (block
functions); caller owns buffers, no allocator in codec or streaming layer;
named buffer types taken as exact pointers at `init`; no `anytype`; `in`/
`out` names for reader/writer pairs (`input`/`output` for a single one);
`Length` spelled out in camelCase; 100-column style; error sets named per
failure class; every spec test cites spec heading.

### 5.1 Four corners

1. **`lz4.encode.compress`** — one-shot frame encode over caller buffers:
   `compress(source: []const u8, target: []u8, options: Options)
   error{BufferTooSmall}!usize`. Writes one deterministic frame: header,
   blocks (split by `options.block_size`), EndMark, optional content
   checksum. Empty source writes header + EndMark (+ checksum).
   `maxCompressedLength(input_len: usize) usize` returns a conservative
   bound: worst header 19 bytes (content size + dict ID flags possible) +
   `ceil(input_len / 65536) * 8` (4-byte block headers + 4-byte block
   checksums at the smallest declared block size) + 4 EndMark + 4 content
   checksum = `input_len + 8*ceil(input_len/65536) + 27` (saturating for
   overflowing lengths). No allocator; scratch from the chosen level
   (~136 KiB fast, ~262 KiB chain/lz4mid, +64 KiB opt) on stack or a
   future `compressBuffered` with `encode.Buffer` (zstd precedent).
2. **`lz4.decode.decompress`** — one-shot frame decode:
   `decompress(source: []const u8, target: []u8) DecompressError!usize`.
   `target` is a capacity cap (`BufferTooSmall` if decoded exceeds it);
   returns decoded bytes written. Skip leading skippable frames, decode
   the next standard frame, ignore trailing bytes (zstd/gzip one-shot
   precedent); empty input → `Truncated`; skippable-only → 0 bytes if the
   parent accepts it as an empty flow (§10 D4). Linked blocks reference
   the already-written target prefix (up to 64 KiB); no extra history
   buffer is needed for one-shot.
3. **`lz4.Writer`** — streaming `std.Io.Writer` compressing one frame;
   `Writer.Buffer` caller-owned; `init(output, buffer, options)`,
   `initInPlace`, `writer`, `finish()` required and terminal,
   `streamAll(in, out, options)` one-call pump. Header written lazily
   before first output (gzip/zlib shape); empty input finish writes
   header+EndMark(+checksum); no content size flag (length unknown, zstd
   Writer precedent); `options.block_size` chooses header BD and block
   split; linked blocks keep the 64 KiB and encoder history state inside
   `Writer.Buffer`.
4. **`lz4.Reader`** — streaming `std.Io.Reader` decoding one frame with
   exact boundary visible; `Reader.Buffer` caller-owned; `init(input,
   buffer)`, `reader`, `err: ?Error` set after `error.ReadFailed`;
   `streamFrame(in, out)` decodes one standard frame, `streamAll(in, out)`
   walks all frames/skippable frames to EOF. Skips skippable frames
   transparently; consumes exactly through the frame footer; leaves
   following bytes unread (concatenation loop composes outside). Exact
   checksum/content-size verification at the footer. Follows every Io
   contract in `src/internal/AGENTS.md` (zero-length poll, sticky
   lifecycle, rebase through ending, StreamTooLong, poison finish).

### 5.2 Levels and block API

Recommendation: keep the existing block entry points and add level/history
forms rather than changing their signatures:

```text
encode.Level = enum(u8) {
    @"1" = 1,   // fast: existing pierrec-derived block encoder (class parity; not liblz4 byte parity)
    @"2" = 2,   // lz4mid, byte pin to liblz4 1.10.0 LZ4_compress_HC(2)
    @"3" ... @"9" = 3..9,  // hash chain, byte pin to LZ4_compress_HC(level)
    @"10" ... @"12" = 10..12, // optimal parser, if the parent takes the full 1-12 seat
    pub fn fromInt(number: u8) ?Level
}
encode.BlockSize = enum(u3) { @"64KB" = 4, @"256KB" = 5, @"1MB" = 6, @"4MB" = 7 }
encode.Options = struct {
    level: Level = .@"1",
    block_size: BlockSize = .@"64KB",
    linked_blocks: bool = false,   // FLG B.Indep = !linked_blocks
    block_checksum: bool = false,
    content_checksum: bool = true, // recommendation: spec-recommended + CLI default
    store_content_size: bool = true, // one-shot writes source.len; Writer omits (cannot know)
}
```

- `encode.compressBlock(source, target)` stays the fast level-1 primitive.
- Add `encode.compressBlockLevel(source, target, level: Level)` (or an
  `encode.BlockOptions` last parameter with defaults) and
  `encode.compressBlockWithHistory(source, target, history: []const u8,
  level: Level)` for linked blocks and dictionaries. `history` is capped at
  the last 64 KiB; offsets cannot exceed 65,535.
- Decode: keep `decode.decompressBlock(source, target)` exact-length.
  Frame blocks do not carry their decoded length, so add
  `decode.decompressBlockBounded(source, target) DecompressError!usize`
  (target is capacity; returns bytes written; rejects decoded > target)
  and `decode.decompressBlockWithHistory(source, target, history:
  []const u8) DecompressError!usize` (bounded + linked history; offsets
  may reach into the last 64 KiB of history). `decompressBlock` can be
  implemented as bounded + exact-length check, keeping its contract.
- Level scale caveat for the README: liblz4 has two scales. In the frame
  scale, level 1 is fast and level 2 is lz4mid; in `LZ4_compress_HC`,
  level 1 is lz4mid and level 2 is identical lz4mid. Choosing the frame
  scale (`1` fast, `2` lz4mid, `3..12` HC/opt) loses no algorithm (lz4mid
  is reachable at 2) and maps directly to `compressionLevel` and the CLI
  `-1..-12` range. If parent prefers HC 1-12 with a separate fast knob,
  say so before the README sketch (§10 D1).

### 5.3 Error sets

`decode.DecompressError` (one-shot, also the inner vocabulary for Reader):

```text
BufferTooSmall,        // target cannot hold decoded output (one-shot only)
Truncated,             // input ends inside header/block/footer, or empty input
BadMagic,              // not 0x184D2204, not 0x184D2A50..5F; legacy handled separately
LegacyFrameUnsupported,// magic 0x184C2102 (recommended out-of-scope named error)
BadVersion,            // FLG version != 01
ReservedBitsSet,       // FLG bit 1 or BD reserved bits set
BadBlockSize,          // BD Block MaxSize ID not 4..7
BadHeaderChecksum,     // HC mismatch
BlockTooLarge,         // block header size > declared block max, or decoded block > max
DecompressionFailed,   // malformed LZ4 block data (block decoder's existing error)
WrongBlockChecksum,    // B.Checksum mismatch (raw compressed bytes)
WrongChecksum,         // C.Checksum mismatch (decoded content)
WrongContentSize,      // C.Size present and decoded count differs
DictionaryRequired,    // DictID flag set with no dictionary support (if chosen)
```

`Reader.Error` = the above minus `BufferTooSmall`, plus `StreamTooLong`,
`ReadFailed`, `EndOfStream` (same shape as zstd/gzip Reader.Error). Names
are proposals; map each to the error-list rows in §2.2 (liblz4's
`ERROR_*` names are the comparison vocabulary). Skippable frames are not
an error if the Reader skips them transparently; truncated skippable data
is `Truncated`.

### 5.4 Buffers, limits, skippable policy

- **Reader.Buffer**: needs compressed-block staging (up to 4 MiB, because
  the block decoder takes a contiguous source slice), a decoded-output
  staging window + 64 KiB linked history (can be one `maxBlock + 64 KiB`
  window), and a ≤19-byte header scratch. For the format maximum 4 MiB
  block: ~8.1 MiB. Recommendation: fixed `Reader.Buffer` sized for 4 MiB
  blocks (all four IDs are emitted by real tools: Python default 64 KB,
  CLI streaming 5 MB file declared BD 7/4 MB, pierrec Writer default 4 MB,
  lz4_flex Auto up to 4 MB), with a named `BlockTooLarge` refusal only for
  IDs outside 4..7. A comptime-parameterized `Reader.Buffer(max_block)`
  (brotli/zstd style) is the compact alternative if the parent wants
  smaller default stacks; sizes: 64 KB→~192 KiB, 256 KB→~576 KiB,
  1 MB→~2.1 MiB, 4 MB→~8.1 MiB.
- **Writer.Buffer**: block assembly (B), compressed block staging (B,
  since compressed is only emitted when < B), 64 KiB linked history,
  encoder state (fast tables 139,264 B or HC 262,200 B + optimal scratch
  65,584 B). Fixed for 4 MiB: ~8.5 MiB; for 64 KiB blocks: ~650 KiB. Same
  fixed-vs-comptime choice; recommend matching Reader's choice or
  `Writer.Buffer(comptime block_size)` with `DefaultBuffer` at 64 KiB.
- **Limits**: max frame header 19 bytes; max block size 4 MiB; max offset
  65,535; skippable user data u32 up to 4 GiB-1 skipped without buffering
  (no allocation based on declared sizes); content size u64 informational,
  compared only at footer (never allocate from it); linked history
  exactly the last 65,536 bytes; no dictionary in this milestone (reject
  DictID flag with `DictionaryRequired` if the parent picks that; never
  emit dictID); legacy rejected with named error; Reader input buffer
  needs to serve the largest single read the reader asks for (at least 4
  bytes for a block header; header can be read bytewise/`readExact`
  through the internal helper — state the exact input-buffer requirement
  in the sketch).
- **Skippable/concatenation policy** (recommended, matches zstd
  precedent and liblz4 frameInfo semantics): `decode.decompress` skips any
  leading skippable frames, decodes the next standard frame, ignores what
  follows; `Reader` skips leading skippable frames, decodes one standard
  frame, consumes exactly through its footer; `Reader.streamAll` walks
  every frame until input ends, with skippable frames producing zero
  output and trailing bytes that are not a frame failing with `BadMagic`.
  Empty input: `Truncated` for one-shot/Reader, clean zero for
  `streamAll`; a skippable-only stream decodes to zero bytes (spec allows
  flows of skippable frames; Python/C/CLI accept). Truncated skippable
  data fails closed `Truncated` (divergences: CLI 1.10.0 silently accepts
  a truncated skippable; lz4_flex surfaces `SkippableFrame` as an
  error and ignores trailing bytes).

### 5.5 Defaults recommendation (parent decides)

| knob | recommendation | why (measured) |
|---|---|---|
| `level` | `.@"1"` fast | existing behavior; HC opt-in |
| `block_size` | 64 KB (`BD=4`) | liblz4 library default/Python default; smallest staging; one-shot may emulate `LZ4F_optimalBSID` reduction for byte parity with liblz4 (report requested size too) |
| `linked_blocks` | false (independent) | CLI default, safest interop; linked opt-in gives 5-11% on multi-block HC |
| `block_checksum` | false | default everywhere; optional corruption detection |
| `content_checksum` | true | spec "recommended"; CLI default true; 4 bytes/frame cost; Python default false is the outlier |
| `store_content_size` | true for one-shot (write source.len; omit flag when 0 to match liblz4/Python), Writer omits | informational + checks; reference cannot emit flag with 0 |
| one-shot single block | emit B.Indep=1 when `source.len <= block_size` | matches liblz4 `LZ4F_compressFrame` forced-independent rule; a one-block frame has no dependencies |
| one-shot block size ID | optionally reduce to smallest standard ID fitting source | matches `LZ4F_optimalBSID` (needed for liblz4 byte parity); otherwise caller's ID is declared verbatim — pick one and pin |
| Dictionary | none this milestone; reject DictID frames `DictionaryRequired`, encoder never sets flag | scope; see §10 D5 |

## 6. Oracle plan

### 6.1 Reference seats and flake/scripts changes

- **Add nixpkgs `lz4` to `flake.nix`** (`nixpkgs#lz4` is 1.10.0, source rev
  `v1.10.0`): it supplies the CLI (`lz4`) used for stream behavior/flag
  sweeps and optionally the `dev`/`lib` outputs for linking a C harness.
  Keep the existing `LZ4_ORACLE_PYTHON` (CPython 3.14 wheel of lz4 4.4.5,
  liblz4 1.9.4) and the `cargo`/`rustc`/`go` seats already in the shell.
  If the C seat links `liblz4`, verify `lz4.dev` include and `lz4.lib`
  paths (the flake has `gcc` available; otherwise use `zig cc` with those
  paths).
- **New C seat** (`scripts/lz4_c/` or a single C file compiled by the
  recipe): The strongest seat and the only way to pin HC parity to
  **1.10.0** (Python bundles 1.9.4). Call `LZ4_compress_fast`,
  `LZ4_compress_HC`, `LZ4_decompress_safe_usingDict`, `LZ4F_compressFrame`
  with explicit preferences, `LZ4F_decompress` with exact-consumption
  reporting, and `XXH32` if needed. Build with `cc -O2 ... -llz4` against
  nixpkgs lz4 1.10.0; run in `just lz4-oracle` beside the existing builds.
- **Extend `scripts/lz4_oracle.py`** (existing module; keeps
  `EXPECTED_ROWS` pinned): add frame rows (below) and HC parity rows; keep
  the current raw-block rows untouched. Parse frame headers/blocks in
  Python to compare block payloads against reference `LZ4_compress_HC`
  outputs and to verify header checksums (can embed the small XXH32
  function, already validated in this research, or shell out to the C
  seat). Check CLI version from `lz4 --version` (≥1.10.0).
- **Extend `scripts/lz4_go/main.go`** with `encode-frame`/`decode-frame`
  subcommands over `github.com/pierrec/lz4/v4` (`NewWriter` with
  `BlockSizeOption`, `ChecksumOption`, `BlockChecksumOption`, `SizeOption`,
  `CompressionLevelOption`; `NewReader`). Note writer is always independent
  and cannot write linked frames; reader supports linked, legacy,
  skippable, concatenation, rejects dictID. Fix/keep the module pin
  v4.1.34.
- **Extend `scripts/lz4_flex/src/main.rs`** (or add a bin) with frame
  encode/decode over `lz4_flex::frame::{FrameEncoder, FrameDecoder,
  FrameInfo, BlockMode, BlockSize}`; no new dependency (same locked crate).
  Account for its known divergences: returns `SkippableFrame(len)` for a
  leading skippable, stops after first frame, ignores trailing bytes,
  accepts missing endmark/truncated block headers; the seat should hold
  our frames to lz4_flex's contract and vice versa as interop rather than
  as a strictness oracle.
- **Extend `src/lz4/oracle.zig`** with commands for our frame encode/decode
  (options/flags/levels), block-level encode at a level, bounded/history
  decode, and frame verdicts (batch accept/refuse over records) for a
  mutation sweep. Keep the existing `encode`/`decode`/`verdicts` block
  commands.
- **`justfile`** (`lz4-oracle` recipe) builds the new harness/C seat and
  runs the extended driver; `flake.nix` adds `lz4`. `scripts/oracle_common.py`
  shapes are reused; frame-specific sizes/boundaries live in
  `lz4_oracle.py`.

### 6.2 Frame rows (both directions)

- **Corpus**: `oracle_common.SHAPES` (empty, text, random, rle, multi-block
  long text) plus frame boundaries: 0, 1, 11, 12, 13, 15, 16, 64K−1, 64K,
  64K+1, 256K±1, 1 MiB, 4 MiB (and a multi-4 MiB no-shrink/random shape if
  budget allows); shapes text/random/two-symbol/mixed.
- **Encoder option matrix** (our frames decoded by references; reference
  frames decoded by ours): block sizes 64 KB/256 KB/1 MB/4 MB;
  independent and linked; content checksum on/off; block checksum on/off;
  content size on/off; combinations at least: default, all flags on,
  checksums off, linked, each block size, empty input. References: C
  1.10.0 (LZ4F + CLI), Python `lz4.frame` (one-shot/streaming), pierrec
  Go, lz4_flex Rust. Also compare our frames against `LZ4F_compressFrame`
  bytes where prefs match (levels 1/3-12 for independent blocks; see HC
  rows).
- **CLI rows**: generate CLI frames on shapes with default, `-1`, `-2`,
  `-3`, `-9`, `-12`, `--fast`, `--no-frame-crc`, `--content-size`, `-BX`,
  `-B4`, `-B5`, `-B6`, `-B7`, `-BD -B4`, `-BD` + large input, stdin pipe
  (no content size) and decode by our harness; decode our frames with the
  CLI (`lz4 -d -c`). Verify CLI 1.10.0 header/block bytes match expected
  C-frame preferences.
- **Boundary/flow rows**: concatenated standard frames, skippable before /
  between / after standard frames, all 16 skippable magics, skippable
  size 0, skippable u32-large declared size skipped without buffering
  (truncated), trailing garbage/zeros after frame (one-shot ignores;
  Reader leaves unread; `streamAll` fails `BadMagic`), empty input, empty
  frame, `0x80000000` empty uncompressed block with/without block
  checksum, linked offset 65,535 across block boundary, independent
  cross-block refusal, content size mismatch (both directions and value
  0), content size u64 extremes.

### 6.3 Corrupt-frame matrix rows

Compare our verdict/error class with C 1.10.0 strict decoder and the
recorded divergences: wrong magic; each wrong version (00/10/11); FLG
reserved bit; BD reserved high bit and low nibble; BD IDs 0..3; wrong HC
(tamper descriptor and recompute); truncated header at every prefix
0..header_len−1; truncated optional fields; content size mismatch ±;
bad block checksum (flip bit; and checksum-over-uncompressed rejection);
bad content checksum; block header size > max (compressed and
uncompressed); declared block size 0x80000000 with and without checksum;
missing/truncated block data and block checksum; missing content checksum;
missing EndMark; trailing bytes; truncated skippable size and user data;
compressed block with malformed LZ4 payload (reuse block golden corrupt
cases inside a frame); decoded block exceeding max block size; frame with
block size ID 4..7 at the declared limit; linked block offset before frame
history; DictID flag set (our refusal vs liblz4 acceptance row);
dictionary-compressed frame off-band (with/without dict in C seat); legacy
magic frame; legacy kernel zero marker (v1.10 CLI rejects; spec 1.6.5
notes v1.11 acceptance).

### 6.4 HC parity rows

- Our `encode` block at levels 2..9 (and 10..12 if implemented) vs C
  1.10.0 `LZ4_compress_HC(level)`: byte equality over sizes/shapes;
  level 1 compared for validity/interop only (ours differs from liblz4
  fast by design; do not assert equality).
- Frame-level parity: our one-shot frame with prefs matching
  `LZ4F_compressFrame` (chosen block size, independent, checksum flags,
  content size) vs C 1.10.0 bytes for levels 2..12; level 1 documented
  mismatch. Include the `LZ4F_compressFrame` optimalBSID/forced-independent
  cases (e.g. 180 KB input at block request 7).
- Linked HC frames: round-trip through all references and decode our
  linked frames; no byte parity with `LZ4F` linked blocks until a continue
  state port exists (record as known non-parity row).

## 7. Fixture inventory

### 7.1 Hand-composed minimal frames (all accepted by all five decoders unless noted)

| label | hex | decoded |
|---|---|---|
| empty frame, no checksums | `04224d1860408200000000` | empty (11 B) |
| literal compressed block | `04224d186040820b000000b068656c6c6f20776f726c6400000000` | `hello world` (27 B; raw block is token `0xb0` + literals; reference encoders store it uncompressed because 12 > 11) |
| uncompressed block | `04224d186040820b00008068656c6c6f20776f726c6400000000` | `hello world` (26 B) |
| content size = 11 | `04224d1868400b00000000000000580b00008068656c6c6f20776f726c6400000000` | `hello world` (34 B; FLG 0x68) |
| content checksum | `04224d186440a70b00008068656c6c6f20776f726c64000000002266bbce` | `hello world` (30 B; content checksum = XXH32("hello world") = `0xcebb6622` LE) |
| block checksum | `04224d187040ad0b00008068656c6c6f20776f726c642266bbce00000000` | `hello world` (30 B; block checksum precedes EndMark) |
| empty + content checksum (CLI empty output) | `04224d186440a700000000055dcc02` | empty (15 B; XXH32("") = `0x02cc5d05` LE) |
| skippable size 0 + empty frame | `502a4d180000000004224d1860408200000000` | empty (19 B; magic 0x184D2A50) |

Linked cross-block fixture (structural, 94 B):

- block 1: uncompressed block of 64 bytes `ABCD` + `0123456789` × 6;
- block 2 raw block: `0x20 5a 5a 42 00 50 61 62 63 64 65` (token 2 literals
  `"ZZ"`, offset 66 LE, match length 4, final token 5 literals `"abcde"`);
- header FLG `0x00` (linked), BD `0x40`, descriptor `00 40`, HC `0x8a`;
  EndMark; decoded `b1 ++ "ZZABCDabcde"` (75 B). In an independent frame
  (FLG `0x20`, descriptor `20 40`, HC `0x03`) all five reject with
  decompression failure/offset error.

Other hand fixtures: linked offset-65,535 frame (64 KiB block 1, block 2
literal + offset 65,535 + match + 5 literals); content-size=0 frame;
block size IDs 4..7 with 100 KB uncompressed block; DictID frame
(`0x61 0x40 ef be ad de ...`); legacy magic + one block frame; corrupt
matrix of §2.3/§7.3.

### 7.2 CLI-generated base64 goldens (proposed)

Generate with the pinned CLI 1.10.0 (deterministic; no timestamps) and
commit as single-line `.base64` under `src/lz4/testdata/` with a
`build.zig` fixtures row (parent/shared file):

- `frame-empty.lz4` — empty input, CLI default (`04224d186440a700000000055dcc02`);
- `frame-text-64k-*.lz4` — a committed small text shape (~1-4 KiB) through
  CLI default (content checksum, independent, 64 KB declared), `--no-frame-crc`,
  `--content-size`, `-BX`, `-B4`, `-BD -B4` on a multi-block input, `-9`
  (HC), `-12` (HC optimal);
- `frame-multi-member.lz4` — CLI concatenation of two/three members
  (exercises Reader.streamAll and exact boundaries);
- keep the literal hex fixtures of §7.1 hand-composed in `golden.zig` (no
  binary fixture needed for minimal cases).
Every generated golden row records the CLI version (`lz4 --version`) and
the exact argv in the AGENTS.md/test header; no test fixture is a GPL
upstream test file.

### 7.3 Corrupt-input matrix (cases and verdicts measured)

See §2.3 T6/T7 for the divergences; the matrix itself is the list in
§6.3. All five decoders agree on the core: bad magic/version/reserved/
block-size-ID/header checksum, content size mismatch both directions, bad
block/content checksum (including block checksum over decoded bytes),
oversize block declared compressed or uncompressed, truncated header/body/
checksums (except lz4_flex's block-header/endmark laxity and CLI's
truncated skippable), linked-vs-independent cross-block offsets.
`docs/specs/lz4-frame-format.md` has no requirement for content checksum
endianness — pin the verified LE bytes in the golden table.

### 7.4 Reference suites usable as fixture sources

- **pierrec/lz4 v4.1.34 `testdata/`** (BSD-3-Clause, copyright Pierre
  Curto; module cache copy): small `.lz4` goldens usable with attribution
  in THIRD_PARTY.md if desired: `repeat.txt.lz4` 59 B, `pg_control.tar.lz4`
  477 B, `gettysburg.txt.lz4` ~1.2 KB, `malformed.block.lz4` 327 B,
  `random.data.lz4` 16 KB, `random_appended.data.lz4` 16 KB,
  `Mark.Twain-Tom.Sawyer.txt.lz4` 250 KB, `Mark.Twain-Tom.Sawyer_linked.txt.lz4`
  3.3 MB (linked-block golden), `Mark.Twain-Tom.Sawyer_legacy.txt.lz4`
  180 KB (legacy), `vmlinux_LZ4_19377.lz4` 11 MB (legacy Linux-kernel
  format). The large files stay out of git; small ones can be committed as
  `.base64` if useful (mostly superseded by our own generated goldens).
- **lz4/lz4 v1.10.0 `tests/`** (GPL-2.0-or-later): read as behavior
  description only (test-lz4-skippable.sh, test-lz4-dict.sh,
  test-lz4-frame-concatenation.sh, test_lz4-contentSize.sh,
  test-lz4-opt-parser.sh, test_custom_block_sizes.sh, `frametest.c`,
  `checkFrame.c`). `tests/goldenSamples/skip.bin` (38 B, magic 0x184D2A5A,
  size 30 zeros) is GPL; **do not vendor**, hand-compose an equivalent.
- **lz4_flex 0.14.2**: tests live inline in `src/` (no corpus); rely on
  our cross-reference frame probes rather than vendoring.
- **Python lz4 4.4.5**: wheel ships only the compiled extension, no test
  files.
- **klauspost/compress**: no frame/HC fixtures.

## 8. Competitor inventory

The plan's fleet competitor rule is klauspost/compress + std always, plus
the strongest native library per codec. For LZ4 frame/HC:

- **liblz4 v1.10.0 (C)** — the reference implementation itself; the only
  native frame + HC library on the box (nixpkgs lz4 1.10.0). Numbers mean:
  the ceiling class for both frame encode/decode and HC; its CLI is also
  the frame-format behavioral oracle. `liblz4` is BSD-2-Clause; CLI
  GPL-2.0-or-later.
- **Python `lz4` 4.4.5** — wrapper over bundled liblz4 **1.9.4**; useful
  interop/behavior oracle and a consumer-language data point, but 1.9.4
  lacks lz4mid (frame level 2 = fast in 1.9.4) and rejects legacy magic;
  do not use it as the HC parity target for level 2.
- **pierrec/lz4 v4.1.34 (Go)** — BSD-3-Clause; frame Writer (independent
  only, block size 4 MB default, content checksum default on, block
  checksum option, size option, HC levels via `CompressionLevelOption`
  levels 1-9 using its own chain/finder, not liblz4 byte-parity), Reader
  (linked, legacy, skippable, concatenation, checksum/content-size
  verification, dictID rejected). Numbers mean: a pure-Go frame+HC
  competitor; frame writer cannot produce linked frames and its HC is a
  different algorithm, so byte-level output comparisons are interop only.
- **lz4_flex 0.14.2 (Rust)** — MIT; the repo's raw-block interop target
  already pinned in `scripts/lz4_flex`. Frame encoder/decoder with
  independent/linked blocks, block/content checksums, content size, auto
  block size, legacy frame support; **no HC** (block fast only); decoder
  has no dictionary support, surfaces skippable as an error, stops after
  one frame, and is lax on some truncations. Numbers mean: Rust consumer
  interop and fast-class competitor, not an HC competitor.
- **klauspost/compress (Go) local checkout** — no frame format and no HC;
  `internal/lz4ref` stays the raw-block fast oracle/competitor it already
  is. No frame row.
- **zig std 0.17.1** — no `std.compress.lz4`; only `std.hash.XxHash32`
  exists (useful as test oracle, not codec). Nothing to compare on frame
  or HC.
- **Frame/HC baseline from our own repo:** current `src/lz4/encode.zig`
  fast block (pierrec-derived): 64 KB text 37,339 B / 552 MB/s (best of
  5000, scratch ReleaseFast), code 27,691 B / 769 MB/s, mixed 57,368 B,
  rle 267 B, random 65,794 B. Its frame overhead per frame will be 4+4
  bytes blocks + header/footer per §1; the bench harness measures local
  rows, fleet claims need the EC2 harness (`bench/`), not these.

## 9. Slice plan for the implementation agent

Order chosen so each slice is independently testable and the frame
decoder exists before the streaming layer; HC is behind the one-shot API
and can land in two slices. File names are proposals; parent owns the
README/API sketch first.

- **S0 — API sketch/README + spec provenance row** (parent, after this
  research): settle §10 decisions, write `src/lz4/README.md` frame/HC API
  section (README-first house rule), add the `docs/specs/README.md` row
  for `lz4-frame-format.md`, decide fixtures/build manifest. Acceptance:
  README reviewed by Matt; provenance row present.
- **S1 — XXH32 + frame descriptor primitives** (`src/lz4/xxh32.zig`,
  `src/lz4/frame.zig`): one-shot and incremental XXH32 with u64 counter;
  frame constants, FLG/BD tables, header write, header parse (all flag
  combinations, optional field order, HC), block-header/footer
  encode/decode helpers, error set definitions. Tests: §3.2 vectors and
  chunked differential vs `std.hash.XxHash32`; header round-trips and the
  header-corruption cases; no codec changes yet. Acceptance: standalone
  tests green; `just test` on the lz4 target.
- **S2 — Block bounded/history decode + one-shot frame decode**
  (`src/lz4/decode.zig`, `frame.zig`, `golden.zig`): add
  `decompressBlockBounded` and `decompressBlockWithHistory` (exact block
  API kept), then `decode.decompress` over caller `target` with skippable
  skip, linked history from target prefix, block/content checksums,
  content-size check, EndMark/footer, error mapping. Tests: all §7.1
  hand fixtures, linked/independent cross-block, offset 65,535, empty
  frame, content size 0, corrupt matrix with sentinel overrun (no writes
  past decoded length), truncation matrix; oracle decode rows against C
  1.10.0/Python/CLI and Go/Rust cross-reference in `/tmp` or scripts.
  Acceptance: decode rows of §6 pass for reference-generated frames and
  the corrupt matrix matches the chosen strict contract.
- **S3 — Fast one-shot frame encode + history-aware fast block encode**
  (`src/lz4/encode.zig`, `frame.zig`, `golden.zig`): `Options`, `Level`
  (level 1 only until S4), `BlockSize`, `maxCompressedLength`,
  `encode.compress` writing header/blocks/EndMark/checksums/content size,
  store-uncompressed-if-not-smaller, block splitting, single-block
  forced-independent/optimalBSID rules per parent decision, and a
  history-aware fast block encoder for linked frames. Tests: deterministic
  bytes pinned for minimal inputs; all reference decoders accept our
  frames; our decoder round-trips all flag/block-size combos; collision of
  block boundaries at 64 KB/256 KB/1 MiB/4 MiB; sentinel round-trip;
  oracle encode rows. Acceptance: `just lz4-oracle` extended encode rows
  green; frame bytes decode through all four references.
- **S4 — HC levels** (`src/lz4/hc.zig` for lz4mid + hash chain/search
  state, optional `src/lz4/hc_opt.zig` for optimal parser; `encode.zig`
  dispatch, `golden.zig`): implement level 2 lz4mid and levels 3-9 hash
  chain first (same search/insert; table params), byte-pinned to C 1.10.0
  `LZ4_compress_HC(level)` and independent `LZ4F_compressFrame` prefs;
  then levels 10-12 optimal parser if the parent takes them (pin to
  `LZ4_compress_HC(10..12)`; use §4.4's price model; add the 65,584-byte
  opt buffer to the encoder buffer/sizing). Linked-block HC uses the
  persistent state; linked parity optional/deferred. Acceptance: byte
  equality across the §4.6 corpus/shapes for implemented levels;
  frame-level parity rows; level 1 explicitly documented as class parity;
  HC buffer sizes and `just test` safe/fast modes green.
- **S5 — Streaming Writer/Reader** (`src/lz4/Writer.zig`,
  `src/lz4/Reader.zig`, `src/internal` reuse as applicable, `fuzz.zig`):
  named `Writer.Buffer`/`Reader.Buffer`, lazy header, `finish` poison,
  exact-boundary Reader, skippable skip, `streamFrame`/`streamAll`,
  Reader error/buffer limits, the internal Io contracts (zero-length poll,
  sticky lifecycle, rebase through ending, StreamTooLong, OverEndPeek).
  Tests: pattern-book regression tests copied per codec; streaming vs
  one-shot byte equality on the corpus; concatenated/skippable/trailing
  policy rows; empty input/empty frame; large skippable skip; sentinel and
  buffer-boundary tests; `just fuzz` frame targets. Acceptance: streaming
  rows in the oracle and fuzz targets green; README buffer sizes/stack
  numbers measured.
- **S6 — Oracle, fixtures, example, docs** (`scripts/lz4_oracle.py`,
  `scripts/lz4_go/main.go`, `scripts/lz4_flex/src/main.rs`, new C seat,
  `flake.nix`, `justfile`, `src/lz4/testdata/*.base64` + `build.zig`
  manifest, `examples/lz4.zig`, `THIRD_PARTY.md`, `CHANGELOG.md`,
  `AGENTS.md`): extend the oracle with §6 rows (frame round-trip, CLI
  matrix, corrupt matrix, HC parity), build the C 1.10.0 seat, add CLI
  version check, update `EXPECTED_ROWS`, switch the example CLI from its
  ad-hoc record framing to real frame streaming (or add frame mode) once
  the library exposes it, commit generated `.base64` goldens with
  provenance, record attribution. Acceptance: `just lz4-oracle` green on
  the full row set; `just check`/lint/docs gates green (parent runs the
  shared checks); no binary files in git; every new format test cites
  `docs/specs/lz4-frame-format.md` heading.

## 10. Open decisions for the parent (ranked)

1. **D1 — Level scale, HC scope, and parity target.** Decide whether
   `encode.Level` is the liblz4 frame/CLI scale (`1` fast, `2` lz4mid,
   `3-9` chain, `10-12` optimal; recommended) or a separate fast option +
   HC 1-12 `LZ4_compress_HC` scale (`1` lz4mid); decide whether to ship all
   levels or stop at 9 first (measurements: 10-12 add 0.3-0.6% over 9 for
   ~2.5× time and a 65 KB DP port — recommend levels 2-9 now, 10-12 as a
   second optional slice); decide parity pin (liblz4 1.10.0 C for levels
   2-12; level 1 stays our pierrec-derived fast class unless a liblz4-fast
   port is requested); decide linked-block HC parity (interop first).
2. **D2 — Buffer types and default sizes (Reader/Writer/encode).**
   `Reader.Buffer` must hold compressed-block staging + decoded staging +
   64 KiB history for frames up to 4 MiB (~8.1 MiB fixed) or be
   comptime-parameterized (`max_block`) with a small default that refuses
   4 MiB frames (`BlockTooLarge`). Real encoders emit 4 MiB frames (CLI
   streaming, pierrec default), so recommendation is 4 MiB capable by
   default; same choice for `Writer.Buffer` (~8.5 MiB fixed at 4 MiB vs
   ~650 KiB at 64 KiB) and whether `encode.compress` stacks ~330 KiB HC
   scratch or takes a caller `encode.Buffer`/`compressBuffered`. This
   sizes the exported types in the README sketch.
3. **D3 — Checksums, content size, and encoder defaults.** Spec permits
   ignoring checksums and skipping content size; all references verify
   checksums and validate content size by default. Recommendation: always
   verify on decode (fail closed, no skip option); validate content size
   (both directions, 0 allowed); encoder defaults content_checksum=true,
   block_checksum=false, content_size flag for one-shot (omit when 0),
   independent blocks, block size 64 KB, and one-shot `optimalBSID` +
   forced-independent rules if byte parity with liblz4 is wanted (else
   declare the requested ID — decide before pinning header bytes).
4. **D4 — Frame concatenation, skippable, trailing, empty policy.**
   Recommendation mirrors zstd: one-shot and Reader decode one standard
   frame (skipping leading skippable frames), ignore trailing bytes in
   one-shot, leave them unread in Reader; `streamAll` walks all frames and
   skippable frames to EOF, trailing bytes not a frame → `BadMagic`;
   skippable-only → zero bytes; empty input → `Truncated` for
   one-shot/Reader, clean zero for `streamAll`; truncated skippable data
   → `Truncated` fail-closed. Record the reference divergences as T5/T6.
5. **D5 — Dictionary surface.** Recommendation for this milestone: no
   dictionary API; decoder rejects a frame with the DictID flag set with
   named `DictionaryRequired` (pierrec/lz4_flex behavior; liblz4/Python/CLI
   ignore the flag — T4 divergence); encoder never sets the flag. The
   alternative is to ignore dictID like liblz4 and let dictionary-using
   blocks fail as `DecompressionFailed`, or add raw `dict: ?[]const u8`
   later (the spec's must-use-same-dictionary rule; dictID optional/off-band;
   independent per block vs linked once at start).
6. **D6 — Legacy frame scope.** Recommendation: reject magic `0x184C2102`
   with named `LegacyFrameUnsupported` (liblz4 LZ4F/Python also reject);
   do not implement legacy decode/encode. Record that CLI/Go/Rust accept
   legacy and that 1.6.5's kernel zero-marker extension is newer than the
   pinned 1.10.0 CLI (T10).
7. **D7 — Block API shape for bounded/history decode and level encode.**
   Frame blocks do not carry decoded lengths, so `decompressBlock`'s
   exact-length contract cannot serve frame decoding; choose between
   public `decompressBlockBounded`/`decompressBlockWithHistory` (and
   `compressBlockLevel`/`compressBlockWithHistory`) vs making them
   internal and keeping the public block API only the exact/fast pair.
   Primitive-first suggests exposing them; naming must be settled in the
   README.
8. **D8 — One-shot `maxCompressedLength` shape and target capacity.**
   Recommendation: one-argument conservative bound `n + 8*ceil(n/65536) +
   27` (covers 19-byte header, block checksums on, content checksum,
   worst 64 KB block headers) like gzip/zlib; `decode.decompress` target
   is a capacity (`BufferTooSmall` if exceeded), returning decoded length;
   does `decompress` skip skippable/ignore trailing per D4. Record spec
   silence on content checksum endianness (T1: all refs LE) and header
   checksum validation (we verify).
