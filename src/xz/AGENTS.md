# Agent notes: xz

The xz container decoder and its private LZMA2/LZMA1 layers. `README.md` is
the user contract; this file is the design register: decisions, the wire
citations the vendored specs lack, the fixture error map, and what the next
slice (the encoder) inherits.

The research contract is `docs/slop/research/xz-notes.md`. Its §4.1 decoder
design, §5 oracle plan, §6 fixtures, §8.1 slice plan D0-D4, and the parent's
settled decisions are the source of the choices below.

## Layout

- `root.zig`: the `compress.xz` namespace: `decode` and `Reader` (no encoder
  yet).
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
   no `compress.lzma` or `compress.lzma2`. This slice is the decoder only;
   `xz.encode`/`xz.Writer` are the later slice.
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
12. **Not in this slice.** The encoder (`xz.encode`, `xz.Writer`), raw LZMA2
    or `.lzma` public surfaces, BCJ/Delta filters, and a bench.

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
- `just fuzz <budget>` runs the targets in `fuzz.zig` (safe only).
- `just xz-oracle` runs `scripts/xz_oracle.py` against the pinned xz CLI
  (5.8.4) and Python's `lzma` module.
