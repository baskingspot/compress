# Agent notes: lz4

`README.md` is the user-facing contract; this file holds the reasons behind it.
The frame research contract is `docs/slop/research/lz4-frame-notes.md` (§§1-10)
and the vendored wire text is `docs/specs/lz4-frame-format.md` (version 1.6.5,
headings cited by name; the frame spec has no numbered sections).

## Design decisions

- Raw blocks and frames are one codec directory. The block layer keeps its
  exact-length `decompressBlock` contract; because frame blocks do not carry
  a decoded length, the bounded and history decoders (`decompressBlockBounded`,
  `decompressBlockWithHistory`) were added as public primitives, and
  `decompressBlock` is the bounded decode checked against `target.len`.
  `BufferTooSmall` on the bounded decode means the target cap was exceeded;
  `DecompressionFailed` means the payload is malformed. The frame decoder
  maps a bounded `BufferTooSmall` to `BufferTooSmall` (one-shot) or
  `StreamTooLong` (streaming) when the caller's cap is the smaller limit, and
  to `BlockTooLarge` when the block's declared maximum is the smaller limit.
- `decode.DecompressError` is the single vocabulary from the research note
  §5.3, composed with the block layer's `DecompressionFailed`. One-shot
  `decompress` and `Reader` use the same names. `Reader.Error` is that set
  minus `BufferTooSmall`, plus `StreamTooLong`, `ReadFailed`, and
  `EndOfStream`. The legacy magic `0x184C2102` is
  `LegacyFrameUnsupported`; a DictID flag is `DictionaryRequired` (no
  dictionary API; the encoder never sets the flag).
- Decode verifies header, block, and content checksums and the content size
  fail-closed (spec silence T2/T3 in the note: the references all verify by
  default). Content checksum is read/written little-endian (T1: all
  references write LE; the spec omits the paragraph's endianness).
- `encode.Level` is the liblz4 frame/CLI scale: `@"1"` is the existing
  pierrec-derived fast block encoder (class parity only), `@"2"` is lz4mid,
  `@"3"..@"9"` are liblz4 v1.10.0 hash chains. Independent-block block output
  and one-shot independent frame output are byte-pinned to liblz4 v1.10.0
  (`LZ4_compress_HC` / `LZ4F_compressFrame`). Level 1 is not byte-pinned.
  Linked-block HC parity is interop-first: our encoder runs the same strategy
  over a logical `history ++ source` prefix and produces valid frames, not
  liblz4's streaming continue-state bytes. The pinned C implementation is
  the nixpkgs lz4 1.10.0 library; Python's `lz4` 4.4.5 bundles liblz4 1.9.4,
  whose level 2 is fast rather than lz4mid (T8) and is not the level-2 pin.
  Levels 10-12 (optimal parser) are implemented and byte-pinned to
  `LZ4_compress_HC(10..12)`; `Level.fromInt` returns null above 12.
- The encoder keeps the existing raw block bound under the new public name
  `encode.maxCompressedBlockLength` (LZ4's `CompressBlockBound`,
  `n + n / 255 + 16`). The parent decision redefines `encode.maxCompressedLength`
  as the frame bound `n + 8 * ceil(n / 65536) + 27` (saturating). Existing
  block callers and tests use the block-bound helper; the frame one-shot uses
  the frame bound. The two bounds cross: the frame bound is smaller than the
  block literal bound at 64 KiB, so the names cannot be merged.
- One-shot frame encode emulates liblz4 `LZ4F_compressFrame` where the API
  has the same knobs: optimalBSID reduction to the smallest standard block
  size fitting the source (a 0-length source reduces to 64 KB), forced
  independent blocks when the source fits one block, content-size field
  written only when the source is non-empty and `store_content_size` is set,
  and a block stored uncompressed when compression is not strictly smaller
  than the source (destination capacity `srcSize - 1`, the reference's rule).
  `Writer` omits content size (unknown), declares `options.block_size`
  verbatim, and emits a partial block on flush/finish; linked blocks keep the
  last 64 KiB history in `Writer.Buffer`.
- Buffers are fixed maximum-envelope types (no comptime block-size
  parameter): `Reader.Buffer` = 4 MiB compressed staging + 4 MiB decoded
  serving region + 64 KiB history, 8,454,144 bytes; `Writer.Buffer` = 4 MiB
  block assembly + 4 MiB compressed staging + 64 KiB history + encoder scratch,
  8,781,880 bytes; `encode.Buffer` = 4 MiB block staging + encoder scratch,
  4,522,040 bytes. The three sizes are pinned by tests. The encoder scratch
  is a union of the fast tables (139,264 B) and the HC state (hash 128 KiB +
  chain 128 KiB + the 65,584-byte optimal DP array + the cursor, 327,736 B as
  a union variant). `encode.compress` dispatches on `options.block_size` to
  per-size `noinline` helpers so only the chosen size's staging array is on
  the stack; the 4 MiB block form needs ~4.3 MiB of stack and
  `compressBuffered` is the constrained thread route. `Writer.streamAll` and
  `Reader.streamFrame/streamAll` take the caller's buffer instead of stacking
  8+ MiB (the `ulimit -s 8192` precedent in the root AGENTS.md).
- Frame policy matches the note's D4: one-shot decode and `Reader` skip
  leading skippable frames and decode one standard frame; one-shot ignores
  trailing bytes, `Reader` leaves them unread and consumes exactly through
  the footer; `Reader.streamAll` walks frames and skippable frames to EOF,
  failing `BadMagic` on trailing non-frame bytes; empty input is `Truncated`
  for one-shot/Reader and clean zero for `streamAll`; valid skippable-only
  input decodes zero bytes (Reader ends cleanly after the skippables);
  truncated skippable data is `Truncated`. Skippable magics are masked
  `& 0xFFFFFFF0` (the pierrec range bug T7 is not copied).
- Streaming lifecycle uses `src/internal/reader.zig`'s generated vtable and
  `State`/`guard`/`fail`, and `src/internal/writer.zig`'s generated vtable and
  `finish` poison. The writer's `Io.Writer.buffer` is the block assembly
  region sliced to `options.block_size`, so `drain`/`rebase`/`flush` split
  blocks at the frame block size regardless of caller write chunks. The
  reader serves decoded bytes straight from `Reader.Buffer.decoded`, appends
  subsequent blocks when a contiguous fill crosses a block boundary, and
  compacts on rebase. Because a fresh 4 MiB block may not fit beside
  unconsumed buffered bytes, such a fill fails `StreamTooLong` rather than
  overflowing; the zero-length poll answers 0 without filling (the same rule
  and rationale as the pattern book). `Reader.rebase` only compacts decoded
  bytes; the footer check runs in `pump` when the fill loop reaches the
  frame end, so an over-the-end peek on a good trailer ends cleanly at the
  exact footer boundary and on a corrupt trailer fails stickily.
- Decoder bounds: block payload staging is at most 4 MiB; decoded blocks are
  at most the declared block maximum; linked history is the last 64 KiB;
  skippable sizes are `u32` and skipped without buffering; content size is
  never used to allocate. `Reader` cap on contiguous data is its 4 MiB
  serving region (`Reader.Buffer.decoded`).
- Raw block encoder: unchanged contract and bytes for level 1. The fast
  match finder works over a logical source view so the history-aware form
  can point candidates into the last 64 KiB of history without copying; when
  history is empty the view is the source slice directly. The HC port uses
  the same logical view: virtual position 0 is the start of history, the
  current block begins after it, and `prefixIdx` is 64 KiB as in liblz4's
  fresh state (hash table zeroed, `lowLimit`/`dictLimit` 64 KiB). This makes
  the independent (history-empty) path byte-identical to liblz4 and lets
  linked blocks seed the tables from history and scan only the current block.

### Previous block-only decisions (kept)

- `max_block_size` is the reference implementation's `0x7E00_0000`. It keeps
  the block bound within a 32-bit `usize`.
- The level-1 encoder follows pierrec/lz4 v4.1.34's fast finder: a
  65,536-entry `u16` table, an 8-KiB occupancy bitmap, three candidates per
  64-bit load, and an adaptive skip. Only the bitmap is cleared. Position
  reconstruction selects the current or previous 64-KiB segment and rejects
  offsets of 65,536 or more.
- The scan reserves its second and third candidate positions inside the
  specification's 12-byte match-start margin. Match extension leaves five last
  literals. Inputs below 14 bytes are literals. Byte parity is not a goal at
  level 1.
- `golden.expectEncoderBlock` walks every unit-test and fuzz round trip. It
  checks the last match's start and the final literal count independently of
  the decoders. `abababbababba` pins the former `s+2` overrun.
- Match extension advances both cursors on an eight-byte mismatch before the
  byte-wise tail. The 25-byte regression in `encode.zig` pins that pairing.
- Decode copies share `internal.match.copyMatch` with Snappy. Exact-sized
  targets cannot use wild stores; the shared kernel's small-offset source is
  padded before its SIMD shuffle.
- The final sequence must end in literals, but its low token bits are ignored.
  The last-five-literals and last-match-12-bytes-from-the-end rules are
  encoder restrictions; the decoder deliberately accepts blocks without those
  margins.

## Testing and oracles

- `golden.zig` covers the block format's 15, 48, and 280 literal examples,
  match extensions, zero-literal sequences, offset 65,535, late matches,
  short final literals, and the corrupt-input matrix. Every case has a
  sentinel region after the exact target. Frame vectors cover the hand-composed
  minimal frames of the research note §7.1, linked cross-block and offset
  65,535 fixtures, content-size 0, DictID refusal, legacy refusal, skippable
  magics, every truncation prefix, and the corrupt-frame matrix; every decode
  checks the sentinel tail.
- Spec citations name `docs/specs/lz4-frame-format.md` headings (for example
  `"Frame Descriptor — Header Checksum"`, `"Data Blocks — Block Size"`,
  `"Skippable Frames — Magic Number"`), and block tests cite
  `docs/specs/lz4-block-format.md`. The research note's §7.1 hand fixtures
  carry two typos that the spec resolves: the linked/independent headers
  omit the FLG version bits (valid linked is `40 40 c0`, independent
  `60 40 82`), and the compressed literal block's size word is 12 (`0x0c`,
  token + 11 literals), not 11.
- `just lz4-oracle` runs 10,071 rows (`EXPECTED_ROWS` pinned): the original
  block rows against pierrec/lz4 v4.1.34, Python `lz4` 4.4.5 (liblz4 1.9.4),
  and lz4_flex 0.14.2; HC levels 2-12 byte parity against the pinned C liblz4
  1.10.0 seat (`scripts/lz4_c`); independent frame byte parity against
  `LZ4F_compressFrame`; the frame option matrix decoded through C, Python, Go,
  and Rust and their frames decoded by ours; the CLI v1.10.0 flag matrix; and
  concatenation, skippable, trailing, and corrupt-frame rows. The C seat is
  the only way to pin level 2 (Python bundles 1.9.4, whose frame level 2 is
  fast). The Go destination is always `CompressBlockBound` for block rows.
  `scripts/lz4_go` and `scripts/lz4_flex` gained `encode-frame`/`decode-frame`
  commands over pierrec/lz4's Writer/Reader and lz4_flex's `FrameEncoder`/
  `FrameDecoder`. `src/lz4/oracle.zig` carries `encode-level`, `encode-frame`,
  `decode-frame`, and `decode-frame-all`.
- Fixtures: hand-composed frame vectors live in `golden.zig`; CLI 1.10.0
  generated frames commit as single-line `.base64` under `src/lz4/testdata/`
  with `build.zig` fixtures manifest rows. Provenance: generated with
  `lz4 v1.10.0 64-bit single-thread` (`lz4 --version`) over the 1,024-byte and
  72,000-byte `the quick brown fox jumps over the lazy dog. ` phrase shapes
  (byte `i` is `phrase[i % phrase.len]`) and the two literal member strings
  `first member\n` and `second member\n`:
  `frame-empty.lz4` (`lz4 -c empty`), `frame-text-default.lz4` (`lz4 -c
  text1k`), `frame-text-nocrc.lz4` (`--no-frame-crc`),
  `frame-text-contentsize.lz4` (`--content-size`),
  `frame-text-blockcrc.lz4` (`-BX`), `frame-text-hc9.lz4` (`-9`),
  `frame-text-linked-b4.lz4` (`-BD -B4 text72k`), and
  `frame-multi-member.lz4` (concatenated `lz4 -c m1` and `lz4 -c m2`). No GPL
  upstream test file is vendored; the CLI is an external process.
- Fuzz targets: block decode/round trip (existing); frame decode with
  sentinel overrun; frame round trip and linked/skippable/truncation shapes;
  Reader lifecycle (zero-length poll, sticky errors, over-end peek, rebase,
  StreamTooLong). Fuzz runs are safe mode with an iteration budget.
- Reference decode buffers: liblz4's frame decoder uses `maxBlockSize + 4`
  compressed staging and `maxBlockSize + 128 KiB` (linked) decoded staging;
  our fixed buffers round both to the format's 4 MiB maximum.
- `examples/lz4.zig` switches from its example-local record framing to the
  real frame Writer/Reader once the library exposes them.

## Performance notes

- The local bench uses 64-KiB inputs, the journal-record size in the issue,
  plus 8-byte rows across every level for the raw-block and one-shot-frame
  paths. The 8-byte rows pin the early exit for inputs below the match
  minimum. Local numbers are not claims. A public comparison needs the EC2
  harness and a results file under `docs/slop/results/`.
- The occupancy bitmap avoids a 128-KiB table clear per call. On the other
  side of that trade, the table is larger than the reference C's small-block
  table. Measure before changing either size.
- The HC port resets its hash table per independent block for parity. Its
  limited-output guards are liblz4's exact `LZ4HC_encodeSequence` checks when
  the target is smaller than `maxCompressedBlockLength(source.len)`, and the
  not-limited path skips those guards, matching `LZ4_compress_HC`'s choice
  from `dstCapacity < LZ4_compressBound(srcSize)`. Frame block attempts pass
  `srcSize - 1`, so they take the limited path and store the block
  uncompressed on failure exactly as `LZ4F_makeBlock` does.
