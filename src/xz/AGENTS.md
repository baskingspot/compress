# Agent notes: xz

The xz container encoder and decoder and their private LZMA2/LZMA1 layers.
`README.md` is the user contract; this file is the design register: decisions,
the wire citations the vendored specs lack, the fixture error map, and the
encoder's ratio measurements.

The research contract is `docs/slop/research/xz-notes.md`. Its §4.1 decoder
design, §4.2 encoder design, §5 oracle plan, §6 fixtures, §8.1 slice plan,
and the parent's settled decisions are the source of the choices below.

## Layout

- `root.zig`: the `compress.xz` namespace: `encode`, `decode`, `Writer`, and
  `Reader`.
- `decode.zig`: the one-shot `decompress`, `DecompressError`, the one-shot IO
  (`OneShotIO`: source slice in, target as the linear history window), and the
  public tests.
- `frame.zig`: the xz container: VLI, Stream Header/Footer, Block Header,
  padding, Index verification (constant-memory SHA-256 pair hash + totals),
  checks' stream format, and `Decoder(IO)` — the shared container walk + LZMA2
  chunk state machine, parameterized over the input/output host.
- `check.zig`: `Kind` (`none`/`crc32`/`crc64`/`sha256`), ID mapping, sizes,
  and the running check state (CRC32 via `internal.crc32`, CRC64 via
  `crc64.zig`, SHA-256 via `std.crypto.hash.sha2.Sha256`).
- `lzma2.zig`: the LZMA2 dictionary-size property decoder, the chunk reset
  state machine (`ResetState` + `classify`, mirroring liblzma
  `lzma2_decoder.c`), the LZMA chunk symbol loop (`decodeLzmaChunk`), and the
  uncompressed chunk copy loop (`copyUncompressedChunk`).
- `lzma.zig`: the LZMA1 model: probability tables (`Probs`, 28,270 bytes for
  LZMA2's `lc + lp <= 4`), property decode, state/reps, literal/length/
  distance decode, symbol classification.
- `range.zig`: the LZMA range decoder (5-byte init, normalize, bit, bit
  trees, reverse trees, direct bits, finish).
- `crc64.zig`: CRC-64/XZ (reflected polynomial `0xC96C5795D7870F42`, slice by
  8, complement in/out), the §6 sample algorithm.
- `range_encode.zig`: the LZMA range encoder (the inverse of `range.zig`):
  `low`/`range`/`cache`, `shiftLow`, bit/tree/reverse-tree/direct-bit
  emission, and the 5-byte finish; writes into a caller slice and flags
  `overflow` when the slice fills (the chunk fallback signal).
- `match_encode.zig`: the HC4-style 4-byte hash-chain match finder over a
  caller window (history + chunk), absolute positions in a `u64` cursor, a
  `u32` truncated-position head table, and `u32` chain distances indexed by
  absolute position modulo `dict_len`; also rep-candidate length probing.
- `lzma_encode.zig`: the LZMA1 model encoder over `lzma.Probs` (shared with
  the decoder: `resetProbs` and the state-transition functions live in
  `lzma.zig`), the symbol emitters (literal normal/matched, simple match, rep
  matches including short rep, length and distance coders), and the chunk
  parser (greedy with one-byte lazy lookahead, cost-scored candidate choice).
- `lzma2_encode.zig`: the LZMA2 chunk emission layer: reset-mode state
  machine (`0x01`/`0x02` uncompressed chunks, `0xE0`/`0xC0`/`0xA0`/`0x80`
  LZMA chunk modes), 64 KiB uncompressed chunk cap, compressed-vs-raw
  fallback, chunk header emission, and the end marker.
- `stream_encode.zig`: the shared Stream/Block emitter: Stream Header, minimal
  12-byte Block Header, LZMA2 chunk emission per 64 KiB chunk, Block Padding,
  Check, single-record Index, Stream Footer, the empty zero-Block Stream, and
  the caller-owned `Buffer(dict_len)`.
- `encode.zig`: the public `xz.encode` surface: `Level`, `Check`, `Options`,
  `maxCompressedLength`, `compress`, `compressBuffered`, `Buffer` alias, and
  the level parameter table.
- `Writer.zig`: the streaming compressing `Io.Writer` over one Stream,
  `Writer.Buffer(dict_len)` alias, `init`, `finish` (poisoned through
  `internal.writer.VTable`), and `streamAll`.
- `Reader.zig`: the streaming `Io.Reader` over one Stream, `Buffer(dict_len)`
  (`ring`, `probs`, `chunk`, `serve`), `RingIO` (ring history + serving
  region), `streamOne`, and `streamAll` with Stream Padding.
- `golden.zig`: hand-composed minimal streams, LZMA2 raw probes, and the
  curated XZ Utils 5.8.4 `tests/files` fixture table (read through the
  generated `fixtures` module).
- `fuzz.zig`, `oracle.zig`: fuzz targets and the decode harness behind
  `just xz-oracle` (`scripts/xz_oracle.py`).
- `testdata/*.base64`: curated XZ Utils 5.8.4 `tests/files` `.xz` vectors,
  single-line base64 (XZ Utils 5.8.4 `tests/files/README` and `COPYING`: 0BSD).
  The 51,316-byte `good-1-delta-lzma2.tiff.xz` and the `.lzma`/`.lz` vectors
  are not vendored.

## Decisions

1. **Namespace `compress.xz` only.** LZMA1/LZMA2 stay private under `src/xz/`;
   no `compress.lzma` or `compress.lzma2`. `compress.xz` exposes exactly the
   four corners `{encode, decode, Writer, Reader}`.
2. **Checks.** Decode supports and verifies None (0), CRC32 (1), CRC64 (4),
   SHA-256 (0xA). Any other Check ID fails `UnsupportedCheck` at the Stream
   Header (fail closed; the xz CLI warns and decodes, Python decodes
   silently; research note T2).
3. **Filters.** Exactly one LZMA2 filter (ID `0x21`, last in the chain) with a
   valid one-byte property; any other filter ID, multi-filter chain, or
   reserved filter count fails `UnsupportedFilter` at the Block Header; a
   malformed property byte fails `BadFilterProperties`. BCJ/ARM64/Delta and
   custom filters are refused, not implemented (research note T13).
4. **LZMA2 property range.** `lc <= 4`, `lp <= 4`, `lc + lp <= 4`, `pb <= 4`
   (liblzma `lzma_lzma_lclppb_decode` / `is_lclppb_valid`; the LZMA spec's
   LZMA2 section states `lc + lp <= 4`). Invalid is `BadLzmaProperties`.
5. **Dictionary buffer.** `Reader.Buffer(comptime dict_len: usize)` and
   `Reader.default_dict_len = 8 MiB` (xz -6 / liblzma default);
   `Reader.DefaultBuffer = Buffer(default_dict_len)`; any `dict_len >= 4096`
   compiles (including the format's 6/12/24 KiB sizes). A Block Header whose
   LZMA2 dictionary exceeds `dict_len` fails `DictionaryTooLarge` before any
   LZMA2 byte (the xz Stream Header has no dictionary field; the Block Header
   is where it first appears). One-shot `decode.decompress(source, target)`
   uses `target` as the history window and needs no ring.
6. **Container policy.** `Reader` decodes one Stream exactly and leaves
   trailing bytes unread. `Reader.streamAll` walks concatenated Streams and
   four-byte null Stream Padding: input's end is a clean end (zero Streams for
   empty input), padding is consumed in four-byte null groups, and garbage
   where a Stream should start or a partial/nonzero padding group fails
   `error.ReadFailed`. `decompress` decodes the first Stream and ignores
   trailing bytes; empty input is `Truncated` for `decompress` and `Reader`.
7. **Range `Corrupted` flag.** Follow the spec's "must also ignore"
   (`lzma-specification.txt`, Range Decoder): only the first-byte-nonzero
   condition is a hard `InvalidRangeCode`; the rest relies on the range
   finish (`CorruptInput`), size checks, distance checks, and the Block Check.
8. **LZMA2 wire authority.** The chunk header/reset rules are not in the
   vendored specs (xz spec §3.2 excludes filter data). The wire authority is
   liblzma 5.8.4 `src/liblzma/lzma/lzma2_decoder.c` (`lzma2_decode`,
   `lzma_lzma2_props_decode`) and `src/liblzma/lzma/lzma_decoder.c`
   (`lzma_decode`, `lzma_decoder_reset`, `lzma_lzma_lclppb_decode`), with
   `range_decoder.h` (`rc_read_init`, `rc_normalize`, `rc_is_finished`).
   Every test that cites chunk rules cites the liblzma function beside
   `xz-file-format.txt §5.3.1`.
9. **Index verification in constant memory.** While Blocks decode, the
   decoder hashes `(unpadded_size, uncompressed_size)` little-endian u64
   pairs with SHA-256 and tracks count, sum of `ceil4(unpadded)` (block size
   with padding), uncompressed sum, and `vli_size(unpadded) +
   vli_size(uncompressed)` (list size). The Index records are hashed the same
   way and the count, totals, and digests compared (`IndexMismatch`); index
   size is capped at 2^34 and stream totals at 2^63 - 1 (`BadIndex`), and
   Unpadded Size must be `>= 5` and `<= 2^63 - 4` (`BadIndex`).
10. **Block compressed-size boundary.** When a Block Header declares
    Compressed Size, the LZMA2 layer reads at most that many bytes: hitting
    the limit while a chunk still needs bytes, or ending the LZMA2 stream
    before it, is `WrongBlockSize`. The real unpadded size is Header +
    compressed bytes consumed + Check size; Block Padding is computed from the
    compressed bytes consumed.
11. **Errors.** `DecompressError` is the format vocabulary without the
    reader-only names; `Reader.Error` is `frame.Error` minus `BufferTooSmall`
    plus `StreamTooLong` (comptime-checked vocabulary in `decode.zig` and
    `Reader.zig`). The fixture error map below is pinned by `golden.zig`.
12. **Encoder namespace and API.** `xz.encode` and `xz.Writer` complete the
    four-corner `compress.xz` namespace (`encode`, `decode`, `Writer`,
    `Reader`); there is no `compress.lzma` namespace and the legacy `.lzma`
    format stays out of scope. `encode.Level` is `enum(u8)` with tags
    `@"0"`..`@"3"` named by the CLI fast-mode presets; `Level.fromInt`
    returns null for 4-9 (the BT4/optimal parser family, not representable).
    `encode.Check` is `enum(u4)` with `none=0, crc32=1, crc64=4, sha256=0xA`.
    `encode.Options` carries `level: Level = .@"1"` and `check: Check =
    .crc64`. `encode.Buffer(dict_len)` and `Writer.Buffer(dict_len)` are the
    same type (`dict_len >= 4096`); `Writer.init` asserts
    `dict_len >= options.level.dictionarySize()` in debug builds, and the
    level (not the buffer capacity) fixes the dictionary size and emitted
    property byte.
13. **Encoder levels and class pin.** Levels `@"0"`..`@"3"` are the liblzma
    fast-mode family (hash chain, lazy parser, `lc=3, lp=0, pb=2`):
    dictionaries 256 KiB (code 12), 1 MiB (16), 2 MiB (18), 4 MiB (20);
    `nice_len` 128/128/273/273; search depth 4/8/24/48. The contract is a
    class pin, not byte parity: streams are valid and decode through the xz
    CLI, Python lzma, and our decoder, and the ratio is measured against
    `xz -0`..`-3` (plus `-6` context) on the oracle shapes; the measured
    numbers live in the README table / below.
14. **Encoder stack and buffers.** No allocation on any codec path.
    `encode.Buffer(dict_len)` / `Writer.Buffer(dict_len)` holds the window
    (`dict_len + 64 KiB` staging), `[dict_len]u32` chain links, a power-of-two
    `u32` hash head table (one bucket per ~4 bytes of `dict_len`, clamped to
    2^10..2^21), a 64 KiB compressed-chunk region, and `lzma.Probs` (28,270
    bytes): about 1.7, 6.2, 12.2, 24.2 MiB for the four level dictionaries.
    `encode.compress` keeps only level `@"0"`'s buffer on the stack (inside
    the ~2 MiB stack budget) and returns `error.BufferRequired` for levels
    `@"1"`..`@"3"`; `compressBuffered` takes the caller's buffer for every
    level. `Writer.Buffer` is the same type; the example CLI allocates it
    from its arena. `maxCompressedLength(n)` is 32 for `n == 0`, else
    `n + 5 * ceil(n / 65536) + 128` (proven against the uncompressed-chunk
    fallback and container overhead, tested on random inputs).
15. **Encoder container emission.** One Stream per call, at most one Block:
    non-empty input gets the minimal 12-byte Block Header (flags 0, filter
    `0x21`, props size 1, dictionary property byte, zero padding, CRC32);
    empty input emits the 32-byte zero-Block Stream matching xz CLI/Python
    for the selected Check. LZMA2 chunks hold at most 64 KiB uncompressed; a
    chunk is emitted as an LZMA chunk only when the range-coded payload is
    smaller than the uncompressed chunk, otherwise as an uncompressed chunk
    (`0x01` first with dictionary reset, `0x02` later), with `need_state_reset`
    after it. LZMA chunk modes: first LZMA chunk `0xE0`; after an uncompressed
    chunk `0xC0` if properties have not been sent else `0xA0`; continuation
    `0x80`. The chunk stream ends with `0x00`; no LZMA EOPM is emitted. Block
    padding is computed from header + LZMA2 bytes (check size is a multiple of
    four); the Check defaults to CRC64; the Index has one record; no
    BCJ/Delta emission. Output is deterministic and the one-shot and an
    un-flushed `Writer` produce identical bytes.
16. **Encoder verification.** Unit tests pin the encoder's own outputs on
    small inputs (not liblzma bytes), round-trip through our decoder with the
    sentinel overrun check, bound `maxCompressedLength`, and drive the
    `Writer` lifecycle (split writes, flush, finish poison). `just xz-oracle`
    add the encode rows: levels 0-3 over the oracle shapes and boundary sizes
    (0, 1, 64 KiB +-1, 1 MiB), the Check matrix, xz CLI and Python
    verification, and the measured ratio report vs `xz -0`..`-3` and `-6`.
    The fuzz target adds an encode round-trip with bounded sizes.
17. **Encoder attribution.** The encoder is an original implementation from
    the LZMA specification and the reference behaviour (not a code port).
    The LZMA2 chunk header and reset rules cite liblzma 5.8.4 alongside
    `xz-file-format.txt §5.3.1`, as the decoder does; THIRD_PARTY.md covers
    this reference. The old-format `.lzma` surface, BCJ/Delta, and a bench
    remain out of scope.

## Encoder ratio measurements

Measured by `just xz-oracle` (the `encode_ratio_report` table) on 2026-12-20
with xz 5.8.4, CRC-64, `-T1`; sizes are bytes. The oracle also asserts a
coarse class band (ours <= xz + max(xz / 4, 64) at the matching level).

| shape | input | ours L0 / L1 / L2 / L3 | xz -0 / -1 / -2 / -3 | xz -6 |
| --- | ---: | --- | --- | ---: |
| text | 8,192 | 148 / 148 / 148 / 148 | 148 / 148 / 148 / 148 | 148 |
| random | 4,096 | 4,156 / 4,156 / 4,156 / 4,156 | 4,156 / 4,156 / 4,156 / 4,156 | 4,156 |
| rle | 133,005 | 180 / 180 / 180 / 180 | 160 / 160 / 160 / 160 | 160 |
| long text | 270,000 | 260 / 260 / 260 / 260 | 216 / 216 / 216 / 216 | 216 |
| word text | 1,275,345 | 383,832 / 386,940 / 397,748 / 402,056 | 390,772 / 386,532 / 397,760 / 401,700 | 355,740 |

Exact workspace sizes (`@sizeOf`, pinned in `encode.zig` tests): `Buffer(4096)`
183,920 bytes; `Buffer(256 KiB)` 1,732,208; `Buffer(1 MiB)` 6,450,800;
`Buffer(2 MiB)` 12,742,256; `Buffer(4 MiB)` 25,325,168. Only level `@"0"`
(1,732,208 bytes, under the 2 MiB stack budget) runs in `encode.compress`'s
stack form; levels 1-3 return `BufferRequired` there. `Buffer(dict_len)` sizes
its hash head as one bucket per ~4 bytes of `dict_len` (2^10..2^21 buckets).

## Fixture error map (XZ Utils 5.8.4 `tests/files`)

One-shot `decompress` decodes the first Stream and ignores trailing bytes;
`streamAll` walks all Streams and padding. `trailing-ok` means one-shot
succeeds with the first Stream's output while `streamAll` fails `ReadFailed`
(garbage or partial padding after the first Stream).

| fixture | one-shot `decompress` | `streamAll` |
|---|---|---|
| `good-0-empty`, `good-0pad-empty` | ok `""` | ok `""` |
| `good-0cat-empty`, `good-0catpad-empty` | ok `""` | ok `""` |
| `good-1-check-{none,crc32,crc64,sha256}` | ok `"Hello\nWorld!\n"` | same |
| `good-1-block_header-{1,2,3}` | ok `"Hello\nWorld!\n"` | same |
| `good-2-lzma2` | ok `"Hello\nWorld!\n"` | same |
| `good-1-lzma2-{1,2,3,4}` | ok 457-byte Lorem text | same |
| `good-1-lzma2-5` | ok `""` | ok `""` |
| `good-1-3delta-lzma2`, `good-1-empty-bcj-lzma2`, `good-1-arm64-lzma2-{1,2}` | `UnsupportedFilter` | `ReadFailed` |
| `unsupported-check` | `UnsupportedCheck` | `ReadFailed` |
| `unsupported-block_header` | `BadPadding` | `ReadFailed` |
| `unsupported-filter_flags-{1,2,3}` | `UnsupportedFilter` | `ReadFailed` |
| `bad-0-backward_size` | `BadBackwardSize` | `ReadFailed` |
| `bad-0-empty-truncated` | `Truncated` | `ReadFailed` |
| `bad-0-footer_magic` | `BadFooterMagic` | `ReadFailed` |
| `bad-0-header_magic` | `BadMagic` | `ReadFailed` |
| `bad-0-index-1`, `bad-0-nonempty_index` | `IndexMismatch` | `ReadFailed` |
| `bad-0cat-alone`, `bad-0cat-header_magic`, `bad-0catpad-empty`, `bad-0pad-empty` | trailing-ok `""` | `ReadFailed` |
| `bad-1-block_header-{1,2,4,5}` | `BadBlockHeader` | `ReadFailed` |
| `bad-1-block_header-3` | `WrongBlockHeaderChecksum` | `ReadFailed` |
| `bad-1-block_header-6` | `IndexMismatch` | `ReadFailed` |
| `bad-1-check-{crc32,crc32-2,crc64,sha256}` | `WrongChecksum` | `ReadFailed` |
| `bad-1-index-huge-uncomp` | `IndexMismatch` | `ReadFailed` |
| `bad-1-lzma2-1` | `BadLzma2Reset` | `ReadFailed` |
| `bad-1-lzma2-2` | `BadMatchDistance` | `ReadFailed` |
| `bad-1-lzma2-3` | `BadLzmaProperties` | `ReadFailed` |
| `bad-1-lzma2-{4,5,8}` | `BadLzma2Reset` | `ReadFailed` |
| `bad-1-lzma2-6` | `BadLzma2Control` | `ReadFailed` |
| `bad-1-lzma2-7` | `CorruptInput` (LZMA EOPM after the chunk's usz; liblzma's `allow_eopm = false` end check) | `ReadFailed` |
| `bad-1-lzma2-{9,10,11}` | `WrongBlockSize` | `ReadFailed` |
| `bad-1-stream_flags-1` | `WrongStreamFlags` | `ReadFailed` |
| `bad-1-stream_flags-2` | `WrongStreamHeaderChecksum` | `ReadFailed` |
| `bad-1-stream_flags-3` | `WrongStreamFooterChecksum` | `ReadFailed` |
| `bad-1-vli-{1,2}` | `BadVli` | `ReadFailed` |
| `bad-2-compressed_data_padding` | `BadPadding` | `ReadFailed` |
| `bad-2-index-{1,2}` | `IndexMismatch` | `ReadFailed` |
| `bad-2-index-3` | `BadPadding` | `ReadFailed` |
| `bad-2-index-4` | `WrongIndexChecksum` | `ReadFailed` |
| `bad-2-index-5`, `bad-3-index-uncomp-overflow` | `BadIndex` | `ReadFailed` |

## Testing

- `just test` runs every decode test with the sentinel overrun check
  (`src/internal/sentinel.zig`) and the fixture table through both entry
  points. Format tests cite `docs/specs/xz-file-format.txt` section numbers,
  `docs/specs/lzma-specification.txt` sections, or the liblzma
  function for the LZMA2 chunk wire rules.
- `just fuzz <budget>` runs the targets in `fuzz.zig` (safe only), including
  the bounded encode round-trip target (`fuzzEncodeRoundTrip`), which drives
  the one-shot encoder and, on half the iterations, the streaming `Writer`
  with split writes and flushes.
- `just xz-oracle` runs `scripts/xz_oracle.py` against the pinned xz CLI
  (5.8.4) and Python's `lzma` module, both decode and encode rows, and prints
  the measured ratio table.
