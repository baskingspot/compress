<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/static/logo-dark.svg">
    <img src="docs/static/logo.svg" alt="compress" height="48">
  </picture>
</h1>

Compression codecs in pure Zig: Snappy, LZ4, DEFLATE, gzip, zlib, Zstandard, Brotli, bzip2, and xz.

`compress` is one Zig module with a namespace per codec. The caller owns
every buffer, and the default APIs do not allocate; the allocator paths say
so in their names or options (zstd's `*Alloc` pumps, brotli's q4+ setup
allocator in `encode.Options`). Streaming goes through `std.Io`. The module
imports only `std` and [fastmem](https://github.com/baskingspot/fastmem).

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/static/throughput-dark.svg">
  <img src="docs/static/throughput.svg" alt="Bar chart of one-shot throughput for nine codecs on 64 KiB inputs, median across eight corpus shapes and seven EC2 targets: snappy encodes fastest at 20 GB/s, flate decodes fastest at 12 GB/s, and bzip2 is slowest at 0.01 and 0.07 GB/s." width="760" height="400">
</picture>

## What is in it

| Namespace                        | Format                       | Support                                               |
| -------------------------------- | ---------------------------- | ----------------------------------------------------- |
| [`snappy`](src/snappy/README.md) | Snappy blocks                | encode, decode, streaming                             |
| [`lz4`](src/lz4/README.md)       | LZ4 blocks and frames        | encode (levels 1-12), decode, streaming               |
| [`flate`](src/flate/README.md)   | raw DEFLATE, RFC 1951        | encode, decode, streaming, preset dictionary          |
| [`gzip`](src/gzip/README.md)     | gzip, RFC 1952, over `flate` | encode, decode, streaming                             |
| [`zlib`](src/zlib/README.md)     | zlib, RFC 1950, over `flate` | encode, decode, streaming, preset dictionary          |
| [`zstd`](src/zstd/README.md)     | Zstandard, RFC 8878          | encode (levels 1-19), decode, streaming, dictionaries |
| [`brotli`](src/brotli/README.md) | Brotli, RFC 7932             | encode (qualities 0-11), decode, streaming            |
| [`xz`](src/xz/README.md)         | xz, LZMA2                    | encode (levels 0-3), decode, streaming                |
| [`bzip2`](src/bzip2/README.md)   | bzip2                        | encode (levels 1-9), decode, streaming                |

Not implemented:

- A zstd dictionary trainer: the zstd CLI trains dictionaries, and this package consumes them.

## Install

```sh
zig fetch --save https://baskingspot.dev/compress/v0.4.0.tar.gz
```

Add the module to your build:

```text
const compress = b.dependency("compress", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("compress", compress.module("compress"));
```

Then import a codec:

```zig
const gzip = @import("compress").gzip;
```

`std` has a `std.compress` of its own. In a file that uses both, bind this module as `compressx`.

`compress` builds with Zig 0.17, and `minimum_zig_version` is `0.17.0`.

## Documentation

- The [guide](https://baskingspot.dev/compress/) says which codec to use for a task, with examples that compile.
- The [API reference](https://baskingspot.dev/compress/api/) documents every symbol.
- [`examples/`](examples/README.md) has a command-line tool for each codec.
- Each codec's README documents its API, error sets, and buffer sizes. The specs are vendored in [`docs/specs/`](docs/specs/README.md).

## Work on it

```sh
just ci       # unit tests, lint, and the cross-target compile gate
just fuzz     # fuzz every codec's targets, 10M iterations each by default
just bench    # local benchmarks
just wasm-demo # build and serve the browser demo
```

Direnv loads the dev shell from `.envrc`, which provides Zig 0.17, zls, ziglint, zigdoc, and the rest. `just` lists every recipe. Numbers from `just bench` are local and are not claims. Comparisons with other libraries are measured on EC2 by the harness in [`bench/`](bench/README.md), which describes the grid and the method.

## License

MIT. See `LICENSE`. Ports and vendored artifacts are listed in [`THIRD_PARTY.md`](THIRD_PARTY.md). The logo files in `docs/static/` are baskingspot marks and are not covered by it. See `docs/static/LICENSE`.

## How it's made

Built with LLM assistance. [How, in detail](https://github.com/baskingspot/.github/blob/main/docs/AI.md).

<a href="https://github.com/baskingspot"><img src="https://raw.githubusercontent.com/baskingspot/.github/main/brand/assets/badge.svg" alt="baskingspot" height="24"></a>
