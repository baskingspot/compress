+++
title = "compress"
+++

Compression codecs in pure Zig: Snappy, LZ4, DEFLATE, gzip, zlib, Zstandard, Brotli, bzip2, and xz.

One module, a namespace per codec, the same buffer discipline everywhere: the caller owns every buffer, the default APIs do not allocate, and every failure has a name. Streaming goes through `std.Io`. The encoders target the speed class — the zstd encoder is byte-identical to `zstd -1` through `zstd -19` at levels 1-19 — and the zstd decoder verifies what the C library does not.

- [Codecs](#codecs): one namespace per format, and which of them are containers over `flate`.
- [Choose std or compress](#choose-std-or-compress): what `std.compress` has in 0.17, and what this package adds. gzip, zlib, Snappy, LZ4, Brotli, bzip2, and the xz container are missing from std entirely; zstd in std is decode-only.
- [One-shot encode and decode](#one-shot-encode-and-decode): the same shape in every codec. Encode returns the compressed length, decode returns the decoded length, and both take caller-owned buffers.
- [Size the buffers](#size-the-buffers): every encoder exports its exact worst case, and decode never writes past the length it returns.
- [Streaming](#streaming): `Writer` and `Reader` over `std.Io`, with one-call pumps.
- [Dictionaries](#dictionaries): zstd dictionaries both directions, the zlib preset, and why there is no trainer in here.
- [Choose a codec](#choose-a-codec): which format for which job, and what each one costs.
- [Errors and corrupt input](#errors-and-corrupt-input): closed error sets, named per failure, `error.BufferTooSmall` before any byte past the cap.
- [Design](#design): how the SIMD code is built, and how to copy one codec out on its own.
- [Performance](#performance): what the 7-target EC2 grid measured, and the rule that local numbers are never claims.
- [Limits](#limits): what has no API, and what is outside this package's scope.

This guide is the recipes. The [API reference](api/) has the contract for every symbol. Each codec's README documents its API, error sets, and buffer sizes in the same terms.

# Getting started

## Install

```sh
zig fetch --save https://baskingspot.dev/compress/v0.4.0.tar.gz
```

Add the module to your build in `build.zig`:

```zig
const compress = b.dependency("compress", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("compress", compress.module("compress"));
```

`compress` builds with Zig 0.17, and `minimum_zig_version` is `0.17.0`.

## Import it

Bind a codec from the module, once per file:

```zig
const compress = @import("compress");
const gzip = compress.gzip;
```

If the file uses only one codec, import it directly:

```zig
const gzip = @import("compress").gzip;
```

`std` has a `std.compress` of its own. In a file that uses both, bind this module as `compressx`:

```zig
const compressx = @import("compress");
const zstd = compressx.zstd; // this package
const std_zstd = std.compress.zstd; // std, decode only
```

## Read the examples

Every example in this guide is a complete file in `docs/examples/`. The test step compiles and runs each one, so the code in this guide builds:

```sh
just test
```

# Codecs

| Namespace                        | Format                | Support                                      |
| -------------------------------- | --------------------- | -------------------------------------------- |
| [`snappy`](api/#compress.snappy) | Snappy blocks         | encode, decode, streaming                    |
| [`lz4`](api/#compress.lz4)       | LZ4 blocks and frames | encode (levels 1-12), decode, streaming      |
| [`flate`](api/#compress.flate)   | raw DEFLATE, RFC 1951 | encode, decode, streaming, preset dictionary |
| [`gzip`](api/#compress.gzip)     | gzip, RFC 1952        | encode, decode, streaming                    |
| [`zlib`](api/#compress.zlib)     | zlib, RFC 1950        | encode, decode, streaming, preset dictionary |
| [`zstd`](api/#compress.zstd)     | Zstandard, RFC 8878   | encode, decode, streaming, dictionaries      |
| [`brotli`](api/#compress.brotli) | Brotli, RFC 7932      | encode (qualities 0-11), decode, streaming   |
| [`xz`](api/#compress.xz)         | xz, LZMA2             | encode (levels 0-3), decode, streaming       |
| [`bzip2`](api/#compress.bzip2)   | bzip2                 | encode (levels 1-9), decode, streaming       |

`flate` is the kernel: `gzip` and `zlib` are containers over it, each adding its framing, its checksum, and its own error names. `snappy`, `lz4`, `zstd`, `brotli`, and `xz` are self-contained.

# Choose std or compress

`std.compress` in Zig 0.17 ships `flate` with both directions, `zstd` with decode only, and the LZMA family. It does not ship gzip, zlib, Snappy, LZ4, Brotli, bzip2, or the xz container at all.

| Format  | std.compress 0.17 | this package                                                  |
| ------- | ----------------- | ------------------------------------------------------------- |
| DEFLATE | both directions   | both, one-shot and streaming, preset history                  |
| gzip    | not present       | both, one-shot and streaming                                  |
| zlib    | not present       | both, one-shot and streaming, preset history                  |
| Snappy  | not present       | both, one-shot and streaming                                  |
| LZ4     | not present       | both, blocks and frames, HC levels 1-12, streaming            |
| zstd    | decode only       | both, byte-identical to `zstd -1` through `-15`, dictionaries |
| Brotli  | not present       | both, one-shot and streaming                                  |
| xz      | decode only       | both, LZMA2 in `.xz`, fast-mode levels 0-3                    |
| bzip2   | not present       | both, levels 1-9, byte-identical to libbzip2                  |
| xz      | decode only       | both, LZMA2 in `.xz`, fast-mode levels 0-3                    |
| bzip2   | not present       | both, levels 1-9, byte-identical to libbzip2                  |

Use std when it has the direction you need and its shape fits. Use this package when you need the missing formats, a zstd encoder, or the same buffer discipline across every codec you touch. The decode paths here also check what std's zstd decoder does not: the frame checksum, the content size, and the dictionary ID, each with a named error.

# One-shot encode and decode

The one-shot shape is identical in every codec:

```zig
{{ load_data(path="examples/oneshot_roundtrip.zig", format="plain") | trim_end }}
```

Encode takes `source` and `target` and returns the compressed length. Decode takes the compressed bytes and a `target` cap and returns the decoded length. `target` on the decode side is a cap, not a promise: the decode may fill the cap on its way to a refusal, but a result that does not fit fails `error.BufferTooSmall` and nothing past the cap is ever written. LZ4's raw block is the exception: it has no decoded-length field, so `target.len` is the exact expected length and a mismatch is `error.DecompressionFailed`; the LZ4 frame decoder takes a cap like the others. For the cap-style codecs, decode never writes past the returned length, so a larger target keeps its tail untouched.

# Size the buffers

Never guess a size. Every encoder exports its exact worst case. Snappy's block form tells the decoder its exact decoded length up front, while an LZ4 caller supplies it through the output buffer:

```zig
{{ load_data(path="examples/choose_buffers.zig", format="plain") | trim_end }}
```

With the exact worst case, `snappy.encode.compressBlock` and `lz4.encode.compressBlock` cannot fail. Decode sizing is the caller's: Snappy carries the length in its block header, LZ4 takes it as the exact target length, and gzip and zlib carry the decoded size only in their trailers. For the cap-style codecs, decode never writes past the returned length, so a larger target keeps its tail untouched. Every codec's test suite pins its output boundary with sentinels.

# Streaming

A `Writer` compresses into an `Io.Writer`, and a `Reader` decompresses from an `Io.Reader`. `finish` is required on the encode side: it writes the trailer. One-call pumps move a whole stream:

```zig
{{ load_data(path="examples/streaming_pump.zig", format="plain") | trim_end }}
```

## Who allocates

The codec holds no allocator, and every call that allocates says so in its name — with one documented exception: Brotli `q4`-`q11` take a working allocator in `encode.Options` (required at those levels) and free it before the call returns. This table is the whole contract:

| Call                                                    | Allocates                                                                             |
| ------------------------------------------------------- | ------------------------------------------------------------------------------------- |
| One-shot `encode` and `decode`                          | Nothing. The caller passes both buffers.                                              |
| `Writer.init` and `Reader.init`                         | Nothing. The caller passes the named `Buffer` type.                                   |
| `Writer.streamAllAlloc` and the `Reader` `*Alloc` pumps | One `DefaultBuffer` from the caller's allocator. It is freed before the call returns. |
| `Io.Writer.Allocating` and `allocRemaining` in examples | Caller-side scaffolding. These belong to the example, not to the codec.               |

A `Buffer` is storage that the codec writes into, not state that it owns. The type's size decides where it lives. `gzip.Writer.Buffer` is 426,636 bytes, so a stack local is fine on a main thread's stack. The zstd and lz4 types are too large for that: `zstd.Reader.DefaultBuffer` is 8 MiB + 256 KiB, `zstd.Writer.DefaultBuffer` is about 1.5 MiB, `lz4.Reader.Buffer` is 8,454,144 bytes, and `lz4.Writer.Buffer` is 8,781,880 bytes, so keep those in static or heap storage. The zstd `*Alloc` pumps take an allocator for exactly that buffer; lz4's one-call pumps take the buffer the caller placed.

A failed allocation from a `*Alloc` pump is `error.OutOfMemory`.

The container codecs are self-delimiting at the member boundary: `gzip.Reader.streamAll` walks every member in a multi-member stream, and the exact boundary stays visible when a caller needs to stop there. Snappy's streaming layer uses Google's framed format: the `sNaPpY` identifier, per-chunk masked CRC-32C, and skippable chunks, so its streams interoperate with other framed-snappy tools. LZ4 streams its standard frame format: `lz4.Reader.streamAll` walks concatenated frames and skips skippable frames, `finish` writes the EndMark and content checksum, and the named buffers hold blocks up to 4 MiB.

# Dictionaries

A dictionary is caller bytes, and both sides must supply the same bytes. zstd takes a parsed `Dictionary`: `parse` reads the formatted form that `zstd --train` writes, and `initRaw` takes any bytes at all, used as history with no entropy tables. The zlib preset is raw bytes in both directions, with FDICT and the DICTID check the RFC describes:

```zig
{{ load_data(path="examples/dictionary_zstd.zig", format="plain") | trim_end }}
```

```zig
{{ load_data(path="examples/dictionary_zlib.zig", format="plain") | trim_end }}
```

The value borrows the file bytes: keep them alive as long as the dictionary is. A raw dictionary carries no ID — a frame made with one decodes without it only until a match reaches back into history that is not there, and fails `error.OffsetTooFar`. A formatted dictionary carries a DICTID, and its frames refuse by name: `DictionaryRequired` when none is supplied, `DictionaryMismatch` for the wrong one. The zlib preset fails the same way. gzip has no dictionary concept (RFC 1952 defines none), and Brotli's static dictionary already ships inside the decoder — RFC 7932 defines no way to supply your own.

There is no trainer in this package, on purpose. Training is a tooling decision the `zstd` CLI already makes well; this package is the consumer side.

# Choose a codec

Pick the format for the job, not the fastest name:

| You need                        | Use    | The trade                                                     |
| ------------------------------- | ------ | ------------------------------------------------------------- |
| The smallest payloads           | zstd   | The heaviest format here; also the best ratio                 |
| Interop with everything         | gzip   | DEFLATE's ratio and speed, universal acceptance               |
| A zlib-shaped wire format       | zlib   | gzip without the file framing, plus a preset dictionary       |
| In-memory blocks, latency-bound | snappy | No ratio to speak of; the framing here is this package's own  |
| LZ4 blocks or frame streams     | lz4    | HC levels 1-12 and streaming; no legacy format or dictionary  |
| Web text, either direction      | brotli | Encoder at qualities 0-11; the static dictionary ships inside |

The zstd encoder is byte-identical to `zstd -1` through `zstd -19` at levels 1-19 on the CLI's file form (levels cross between the fast, dfast, greedy, lazy, lazy2, btlazy2, btopt, btultra, and btultra2 finders by input size class, with the post-sequence block splitter from level 13 and btultra2's two-pass first block from level 16); its `Level` enum has `@"1"` through `@"19"`, and another number is not representable. Encoder dictionaries are pinned at levels 1-3; levels 4-19 refuse one with `error.DictionaryUnsupported` until the dedicated dictionary search lands. The DEFLATE encoder's `Level` has `@"1"` (fixed-Huffman and stored blocks) and `@"6"` (dynamic-Huffman, byte-identical to klauspost/compress's level 6); `gzip` and `zlib` take the same type.

# Errors and corrupt input

Every failure has a name, the sets are closed per codec, and the names say what was wrong with the bytes rather than which layer noticed:

```zig
{{ load_data(path="examples/errors_named.zig", format="plain") | trim_end }}
```

Hostile input gets error returns, never assertions: the decoders treat every input as untrusted, and the fuzz suites pin the error names per mutation class. Truncated input fails by name too — `error.Truncated` for a DEFLATE stream cut before its final block, and each container adds its own names for its framing (`error.BadHeader` for gzip's magic, `error.BadMagic` for zstd's).

# Design

- Vector code uses `@Vector` and `std.simd`, sized at compile time for the build target. The one inline-assembly kernel is the snappy decoder's byte shuffle, `tbl` on aarch64 and `pshufb` on x86, with a portable fallback.
- A codec can be copied out on its own: its directory and `src/internal/`, plus `src/flate/` for gzip and zlib, under one module root. The copy needs only `std` and fastmem.

# Performance

The chart is one-shot throughput on 64 KiB inputs, in GB/s: the median across
eight corpus shapes and seven EC2 targets. Encode and decode use the default
classes: snappy blocks; lz4, flate, gzip, zlib, zstd, and xz at level 1; brotli
at quality 3; bzip2 at level 9.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="throughput-dark.svg">
  <img src="throughput.svg" alt="Bar chart of one-shot throughput for nine codecs on 64 KiB inputs, median across eight corpus shapes and seven EC2 targets: snappy encodes fastest at 20 GB/s, flate decodes fastest at 12 GB/s, and bzip2 is slowest at 0.01 and 0.07 GB/s." width="760" height="400">
</picture>

The input's shape matters as much as the codec: across the eight shapes each
codec's median moves by 6x to 300x (the narrowest is lz4 decode, the widest
flate decode). The median encode rate spans 0.01 GB/s for bzip2's level 9 to 20
for snappy; decode stays between 0.07 for bzip2 and 12 for flate.

The run is five interleaved rounds with an A/A control on each target, on the
seven EC2 targets in [`bench/README.md`](https://github.com/baskingspot/compress/blob/main/bench/README.md).
Local `just bench` numbers are not claims. The chart is generated by `just
plot` from the recorded run.

# Limits

- LZ4 supports blocks and frames: levels 1-12 (level 1 fast, levels 2-12 HC byte-pinned to liblz4), streaming, and skippable frames. There is no legacy frame format or dictionary API, and linked-block HC is interop-only (not byte-pinned).
- The Brotli encoder implements qualities 0-11 (`encode.Level` carries all twelve tags); q10 and q11 are the optimal-parse zopfli classes, byte-identical to the pinned CLI's file form like q0-q9, and slow by design. Qualities 4-11 allocate their working state from `encode.Options.allocator` and return `error.AllocatorRequired` when it is null; q10/q11 allocate per-block working arrays as they encode, and a `Writer` whose allocator fails mid-stream reports `WriteFailed`.
- There is no zstd dictionary trainer. The `zstd` CLI trains, and this package consumes.
- The zstd encoder implements levels 1-19 (`Level` carries those nineteen tags). Levels 13-15 add the post-sequence block splitter, `btultra`'s optimal parser, and the Huffman optimal-depth search; levels 16-19 run the optimal parser in every size class and add `btultra2`'s two-pass first block, literals floor 8, and minGain shift 8, with level 19's 80 MiB shared table pool (`encode.Buffer(.@"19")` is about 81.3 MiB and `Writer.Buffer(.@"19", 23)` about 89.5 MiB, while level 19's 8 MiB window fits the default decoder exactly). Levels 20 and up (`--ultra`'s wider windows and LDM) are not representable. Encoder dictionary parity covers levels 1-3; levels 4-19 return `error.DictionaryUnsupported` for a dictionary. The streaming `Writer` is byte-pinned only at level 1; levels 2-19 are valid streaming classes checked round-trip.
- The `xz` encoder implements the CLI fast-mode classes 0-3 (256 KiB to 4 MiB dictionaries); levels 4-9 (BT4/optimal parser) are not representable, and the ratio is a class pin against `xz -0`..`-3`, not byte parity. Encoder and decoder handle `.xz` Streams whose Blocks use a single LZMA2 filter: the BCJ, ARM64, and Delta filters are refused with `UnsupportedFilter`, the legacy `.lzma` format is out of scope, and reserved Check IDs are refused (`UnsupportedCheck`). The encoder emits one Stream with one Block (or the 32-byte zero-Block Stream for empty input) and no BCJ/Delta filters.
- The bzip2 encoder implements levels 1-9 (byte-identical to libbzip2 1.0.8's `bzip2 -<level> -c` and Python `bz2.compress`, default 9) with the fixed 7,518,052-byte level-9 workspace at every level; it always writes the non-randomized bit. The decoder reads levels 1 through 9, including randomized blocks.
