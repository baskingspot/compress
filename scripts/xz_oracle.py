"""Check the xz encoder and decoder against the reference xz CLI and Python's lzma module.

Decode rows: every stream the reference encoders produce must decode
byte-exact through our one-shot `decode.decompress` and the streaming
`Reader` (`streamOne` and `streamAll`). The matrix covers the reference
shapes at presets and across the Check types, Python `lzma` preset and LZMA2
property corners, multi-Block and multi-Stream files with four-byte Stream
Padding, the curated XZ Utils 5.8.4 `tests/files` fixtures committed under
`src/xz/testdata/`, and a corruption/truncation battery that pins named
errors at the harness boundary.

Encode rows: our `xz.encode` streams at levels 0-3 must decode byte-exact
through the xz CLI, Python's `lzma.LZMADecompressor`, and our own decoder,
with the Stream/Block/Index/Footer structure parsed independently in Python
(VLIs, CRCs, Check field, LZMA2 chunk controls and reset modes) and the
measured sizes reported against `xz -0`..`-3` and `-6` for the class pin.

The harness is `src/xz/oracle.zig` (built by `zig build xz-oracle-harness` as
`zig-out/bin/xz-oracle`); the shared plumbing is `scripts/oracle_common.py`.
The xz CLI and Python's `lzma` come from the devshell. Run it with
`just xz-oracle`.
"""

import base64
import hashlib
import lzma
import random
import subprocess
import zlib

import oracle_common as common

root = common.ROOT
harness = root / "zig-out/bin/xz-oracle"
testdata = root / "src/xz/testdata"

CHECK_IDS = {
    "none": lzma.CHECK_NONE,
    "crc32": lzma.CHECK_CRC32,
    "crc64": lzma.CHECK_CRC64,
    "sha256": lzma.CHECK_SHA256,
}
CHECK_SIZES = {"none": 0, "crc32": 4, "crc64": 8, "sha256": 32}

# Reader dictionary caps the harness instantiates; the xz presets declare at
# most 64 MiB (preset 9), the default cap is 8 MiB.
DICT_8M = 8 * 1024 * 1024
DICT_64M = 64 * 1024 * 1024
DICT_4K = 4096
DICT_64K = 65536
DICT_1M = 1024 * 1024

rows = 0


def ok() -> None:
    global rows
    rows += 1


def run_xz(data: bytes, args: list[str]) -> subprocess.CompletedProcess:
    """Run the xz CLI with `data` on stdin and `args`."""
    return subprocess.run(
        ["xz", *args],
        input=data,
        capture_output=True,
        check=False,
    )


def xz_encode(data: bytes, preset: int, check: str) -> bytes:
    res = run_xz(
        data,
        ["--format=xz", f"--check={check}", "-T1", f"-{preset}", "-c"],
    )
    if res.returncode != 0:
        raise AssertionError(f"xz encode failed: {res.stderr.decode().strip()}")
    return res.stdout


def py_xz(data: bytes, check: int, preset: int | None = None, filters=None) -> bytes:
    if filters is not None:
        return lzma.compress(data, format=lzma.FORMAT_XZ, check=check, filters=filters)
    return lzma.compress(data, format=lzma.FORMAT_XZ, check=check, preset=preset)


def decode_ok(data: bytes, cap: int) -> bytes:
    res = common.run_harness(harness, "decode", data, str(cap))
    if res.returncode != 0:
        raise AssertionError(f"decode failed: {res.stderr.decode().strip()}")
    return res.stdout


def decode_err(data: bytes, cap: int, want: str | None = None) -> str:
    res = common.run_harness(harness, "decode", data, str(cap))
    if res.returncode == 0:
        raise AssertionError(f"decode unexpectedly succeeded ({len(res.stdout)} bytes)")
    err = res.stderr.decode().strip()
    if want is not None and want not in err:
        raise AssertionError(f"decode error {err!r}, wanted {want!r}")
    return err


def reader_ok(command: str, data: bytes, dict_cap: int) -> bytes:
    res = common.run_harness(harness, command, data, str(dict_cap))
    if res.returncode != 0:
        raise AssertionError(f"{command} failed: {res.stderr.decode().strip()}")
    return res.stdout


def reader_err(command: str, data: bytes, dict_cap: int, want: str | None = None) -> str:
    res = common.run_harness(harness, command, data, str(dict_cap))
    if res.returncode == 0:
        raise AssertionError(f"{command} unexpectedly succeeded ({len(res.stdout)} bytes)")
    err = res.stderr.decode().strip()
    if want is not None and want not in err:
        raise AssertionError(f"{command} error {err!r}, wanted {want!r}")
    return err


def expect_stream(data: bytes, expected: bytes, dict_cap: int = DICT_8M) -> None:
    """A complete single-Stream file through all three entry points."""
    got = decode_ok(data, len(expected))
    if got != expected:
        raise AssertionError(f"decode bytes differ: {len(got)} vs {len(expected)}")
    for command in ("stream-one", "stream-all"):
        got = reader_ok(command, data, dict_cap)
        if got != expected:
            raise AssertionError(f"{command} bytes differ: {len(got)} vs {len(expected)}")
    ok()


def dict_cap_for(preset: int) -> int:
    # xz presets: -0 256 KiB, -1 1 MiB, -2 2 MiB, -3 4 MiB, -4 4 MiB, -5 8 MiB,
    # -6 8 MiB, -7 16 MiB, -8 32 MiB, -9 64 MiB.
    return DICT_64M if preset >= 7 else DICT_8M


def check_matrix() -> None:
    """Reference shapes at presets and Checks, xz CLI and Python lzma."""
    shapes = {**common.SHAPES, "hello": b"Hello\nWorld!\n"}
    for name, data in shapes.items():
        for check in CHECK_IDS:
            stream = xz_encode(data, 6, check)
            expect_stream(stream, data, dict_cap_for(6))
    for preset in range(10):
        for name in ("hello", "text"):
            data = shapes[name]
            stream = xz_encode(data, preset, "crc64")
            expect_stream(stream, data, dict_cap_for(preset))
    for preset in (0, 1, 9):
        for name in ("random", "rle", "long text (multi-block)"):
            data = shapes[name]
            stream = xz_encode(data, preset, "crc32")
            expect_stream(stream, data, dict_cap_for(preset))
    # The CLI's default threading (auto) on a small shape: the stream and its
    # header still decode (single-Block on this size).
    data = shapes["text"]
    res = run_xz(data, ["--format=xz", "--check=crc64", "-c"])
    if res.returncode != 0:
        raise AssertionError("xz default-thread encode failed")
    expect_stream(res.stdout, data, DICT_8M)
    # Python lzma presets and Check matrix.
    for preset in (0, 1, 3, 6, 9):
        for check_id in CHECK_IDS.values():
            stream = py_xz(shapes["text"][:4096], check_id, preset=preset)
            expect_stream(stream, shapes["text"][:4096], dict_cap_for(preset))
    for check_id in CHECK_IDS.values():
        for data in (b"", b"Hello\nWorld!\n", shapes["random"]):
            stream = py_xz(data, check_id, preset=6)
            expect_stream(stream, data, DICT_8M)
    # The dictionary cap: an 8 MiB stream refuses Buffer(4096) and a 64 MiB
    # stream refuses Buffer(8 MiB) at the Block Header, before payload; the
    # one-shot and a big-enough Reader decode them.
    hello = b"Hello\nWorld!\n"
    stream6 = xz_encode(hello, 6, "crc64")
    reader_err("stream-one", stream6, DICT_4K, "DictionaryTooLarge")
    if decode_ok(stream6, len(hello)) != hello:
        raise AssertionError("one-shot failed the 8 MiB stream")
    long_text = shapes["long text (multi-block)"]
    stream9 = xz_encode(long_text[:200_000], 9, "crc64")
    reader_err("stream-one", stream9, DICT_8M, "DictionaryTooLarge")
    if decode_ok(stream9, 200_000) != long_text[:200_000]:
        raise AssertionError("one-shot failed the 64 MiB stream")
    ok()


def property_corners() -> None:
    """Python lzma LZMA2 property corners: dict sizes and lc/lp/pb."""
    data = (b"the quick brown fox jumps over the lazy dog. " * 40)[:1800]
    corners = [
        (4096, 0, 0, 0),
        (4096, 4, 0, 0),
        (4096, 0, 4, 0),
        (4096, 2, 1, 0),
        (4096, 4, 0, 4),
        (4096, 0, 0, 4),
        (6144, 3, 0, 2),
        (12288, 1, 2, 3),
        (65536, 2, 1, 1),
    ]
    for dict_size, lc, lp, pb in corners:
        filters = [
            {
                "id": lzma.FILTER_LZMA2,
                "dict_size": dict_size,
                "lc": lc,
                "lp": lp,
                "pb": pb,
            }
        ]
        stream = py_xz(data, lzma.CHECK_CRC64, filters=filters)
        expect_stream(stream, data, DICT_64K)
        if decode_ok(stream, len(data)) != data:
            raise AssertionError(f"one-shot failed corner {dict_size},{lc},{lp},{pb}")
        if dict_size == 4096 and reader_ok("stream-one", stream, DICT_4K) != data:
            raise AssertionError(f"4 KiB buffer failed corner {lc},{lp},{pb}")
        ok()
    ok()


def structure_rows() -> None:
    """Multi-Block files, concatenated Streams, Stream Padding, trailing."""
    hello = b"Hello\nWorld!\n"
    second = b"second payload\n"
    long_text = common.SHAPES["long text (multi-block)"]
    # Multi-block: xz --block-size=64KiB on a 270 KiB input.
    res = run_xz(
        long_text,
        [
            "--format=xz",
            "--block-size=64KiB",
            "--check=crc32",
            "-T1",
            "-6",
            "-c",
        ],
    )
    if res.returncode != 0:
        raise AssertionError(f"multi-block encode failed: {res.stderr.decode().strip()}")
    expect_stream(res.stdout, long_text, DICT_8M)
    if decode_ok(res.stdout, len(long_text)) != long_text:
        raise AssertionError("one-shot multi-block mismatch")

    a = xz_encode(hello, 6, "crc32")
    b = xz_encode(second, 1, "sha256")
    concat2 = hello + second
    # Two concatenated Streams, no padding.
    if decode_ok(a + b, len(hello)) != hello:
        raise AssertionError("one-shot must decode only the first Stream")
    if reader_ok("stream-one", a + b, DICT_8M) != hello:
        raise AssertionError("stream-one must decode only the first Stream")
    if reader_ok("stream-all", a + b, DICT_8M) != concat2:
        raise AssertionError("stream-all must decode both Streams")
    ref = run_xz(a + b, ["-dc"])
    if ref.returncode != 0 or ref.stdout != concat2:
        raise AssertionError("xz -dc disagrees on concatenated Streams")
    ok()
    # Padding between (4 and 8 zero bytes) and trailing (4 and 8).
    for between in (0, 4, 8):
        for after in (0, 4, 8):
            framed = a + b"\x00" * between + b + b"\x00" * after
            if reader_ok("stream-all", framed, DICT_8M) != concat2:
                raise AssertionError(f"stream-all padding mismatch {between}/{after}")
            ref = run_xz(framed, ["-dc"])
            if ref.returncode != 0 or ref.stdout != concat2:
                raise AssertionError(f"xz -dc padding mismatch {between}/{after}")
            if decode_ok(framed, len(hello)) != hello:
                raise AssertionError("one-shot padding mismatch")
            ok()
    # Partial padding or garbage: stream-all refuses, one-shot ignores trailing.
    for pad in (1, 2, 3, 5):
        bad_tail = a + b"\x00" * pad
        if decode_ok(bad_tail, len(hello)) != hello:
            raise AssertionError("one-shot must ignore trailing bytes")
        reader_err("stream-all", bad_tail, DICT_8M)
        ok()
        bad_between = a + b"\x00" * pad + b
        reader_err("stream-all", bad_between, DICT_8M)
        ok()
    reader_err("stream-all", a + b"garbage", DICT_8M)
    ok()
    # The empty-Stream family: an empty input is zero Streams for the walk,
    # and the 32-byte/36-byte empty Streams decode empty.
    fetch = reader_ok("stream-all", b"", DICT_8M)
    if fetch != b"":
        raise AssertionError("empty input must be zero Streams")
    ok()


def fixture_rows() -> None:
    """The curated XZ Utils 5.8.4 tests/files vectors under src/xz/testdata."""
    good_refused = {
        "good-1-3delta-lzma2.xz",
        "good-1-empty-bcj-lzma2.xz",
        "good-1-arm64-lzma2-1.xz",
        "good-1-arm64-lzma2-2.xz",
    }
    trailing_ok = {
        "bad-0cat-alone.xz",
        "bad-0cat-header_magic.xz",
        "bad-0catpad-empty.xz",
        "bad-0pad-empty.xz",
    }
    unsupported_errors = {
        "unsupported-check.xz": "UnsupportedCheck",
        "unsupported-block_header.xz": "BadPadding",
        "unsupported-filter_flags-1.xz": "UnsupportedFilter",
        "unsupported-filter_flags-2.xz": "UnsupportedFilter",
        "unsupported-filter_flags-3.xz": "UnsupportedFilter",
    }
    bad_errors = {
        "bad-0-backward_size.xz": "BadBackwardSize",
        "bad-0-empty-truncated.xz": "Truncated",
        "bad-0-footer_magic.xz": "BadFooterMagic",
        "bad-0-header_magic.xz": "BadMagic",
        "bad-0-index-1.xz": "IndexMismatch",
        "bad-0-nonempty_index.xz": "IndexMismatch",
        "bad-1-block_header-1.xz": "BadBlockHeader",
        "bad-1-block_header-2.xz": "BadBlockHeader",
        "bad-1-block_header-3.xz": "WrongBlockHeaderChecksum",
        "bad-1-block_header-4.xz": "BadBlockHeader",
        "bad-1-block_header-5.xz": "BadBlockHeader",
        "bad-1-block_header-6.xz": "IndexMismatch",
        "bad-1-check-crc32.xz": "WrongChecksum",
        "bad-1-check-crc32-2.xz": "WrongChecksum",
        "bad-1-check-crc64.xz": "WrongChecksum",
        "bad-1-check-sha256.xz": "WrongChecksum",
        "bad-1-index-huge-uncomp.xz": "IndexMismatch",
        "bad-1-lzma2-1.xz": "BadLzma2Reset",
        "bad-1-lzma2-2.xz": "BadMatchDistance",
        "bad-1-lzma2-3.xz": "BadLzmaProperties",
        "bad-1-lzma2-4.xz": "BadLzma2Reset",
        "bad-1-lzma2-5.xz": "BadLzma2Reset",
        "bad-1-lzma2-6.xz": "BadLzma2Control",
        "bad-1-lzma2-7.xz": "CorruptInput",
        "bad-1-lzma2-8.xz": "BadLzma2Reset",
        "bad-1-lzma2-9.xz": "WrongBlockSize",
        "bad-1-lzma2-10.xz": "WrongBlockSize",
        "bad-1-lzma2-11.xz": "WrongBlockSize",
        "bad-1-stream_flags-1.xz": "WrongStreamFlags",
        "bad-1-stream_flags-2.xz": "WrongStreamHeaderChecksum",
        "bad-1-stream_flags-3.xz": "WrongStreamFooterChecksum",
        "bad-1-vli-1.xz": "BadVli",
        "bad-1-vli-2.xz": "BadVli",
        "bad-2-compressed_data_padding.xz": "BadPadding",
        "bad-2-index-1.xz": "IndexMismatch",
        "bad-2-index-2.xz": "IndexMismatch",
        "bad-2-index-3.xz": "BadPadding",
        "bad-2-index-4.xz": "WrongIndexChecksum",
        "bad-2-index-5.xz": "BadIndex",
        "bad-3-index-uncomp-overflow.xz": "BadIndex",
    }
    files = sorted(testdata.glob("*.base64"))
    if not files:
        raise AssertionError("no fixtures under src/xz/testdata")
    for path in files:
        name = path.name[: -len(".base64")]
        data = base64.b64decode(path.read_text())
        ref = run_xz(data, ["-dc"])
        if name.startswith("good-") and name not in good_refused:
            if ref.returncode != 0:
                raise AssertionError(f"xz -dc failed on {name}")
            expected = ref.stdout
            if decode_ok(data, max(len(expected), 1)) != expected:
                raise AssertionError(f"one-shot mismatch on {name}")
            if reader_ok("stream-all", data, DICT_8M) != expected:
                raise AssertionError(f"stream-all mismatch on {name}")
            if reader_ok("stream-one", data, DICT_8M) != expected:
                raise AssertionError(f"stream-one mismatch on {name}")
            ok()
        elif name in good_refused:
            if ref.returncode != 0:
                raise AssertionError(f"xz -dc failed on {name}")
            decode_err(data, 1024 * 1024, "UnsupportedFilter")
            reader_err("stream-all", data, DICT_8M)
            ok()
        elif name in unsupported_errors:
            want = unsupported_errors[name]
            decode_err(data, 1024 * 1024, want)
            reader_err("stream-all", data, DICT_8M)
            ok()
        elif name in trailing_ok:
            if ref.returncode == 0:
                raise AssertionError(f"xz -dc accepted {name}")
            if decode_ok(data, 1024) != b"":
                raise AssertionError(f"one-shot must decode the first Stream of {name}")
            reader_err("stream-all", data, DICT_8M)
            ok()
        elif name in bad_errors:
            if ref.returncode == 0:
                raise AssertionError(f"xz -dc accepted {name}")
            decode_err(data, 1024 * 1024, bad_errors[name])
            reader_err("stream-all", data, DICT_8M)
            ok()
        else:
            raise AssertionError(f"unclassified fixture {name}")


def hello_streams() -> dict[str, bytes]:
    """Python lzma 'Hello\\nWorld!\\n' streams per Check, for offsets."""
    out = {}
    for name, check_id in CHECK_IDS.items():
        out[name] = lzma.compress(b"Hello\nWorld!\n", format=lzma.FORMAT_XZ, check=check_id)
    return out


def hello_offsets(check: str) -> dict[str, int]:
    """The hello Stream's fields: Python lzma writes a 12-byte Block Header,
    one uncompressed LZMA2 chunk (`01 00 0c` + 13 bytes + `00` = 17 bytes),
    3 padding zeros, the Check, the 8-byte Index, and the 12-byte Footer."""
    check_size = CHECK_SIZES[check]
    block_end = 12 + 12 + 17
    check_start = block_end + 3
    index_start = check_start + check_size
    footer_start = index_start + 8
    return {
        "check_start": check_start,
        "index_start": index_start,
        "footer_start": footer_start,
    }


def recompute_header_flags(data: bytearray, flags: bytes) -> None:
    data[6:8] = flags
    data[8:12] = (zlib.crc32(flags) & 0xFFFFFFFF).to_bytes(4, "little")


def corruption_battery() -> None:
    """Truncation at every offset, bit flips, padding, and named metadata
    errors over the hello Streams."""
    streams = hello_streams()
    streams["empty_crc32"] = lzma.compress(b"", format=lzma.FORMAT_XZ, check=lzma.CHECK_CRC32)
    # Truncation: every strict prefix of the crc32 hello Stream is refused.
    crc32_stream = streams["crc32"]
    for cut in range(len(crc32_stream)):
        decode_err(crc32_stream[:cut], 64)
        ok()

    # One-bit flips over every byte of the crc32, crc64, and sha256 Streams:
    # each one is detected (metadata CRC, structure, LZMA, or the Block Check).
    for check in ("crc32", "crc64", "sha256"):
        stream = streams[check]
        for at in range(len(stream)):
            mutated = bytearray(stream)
            mutated[at] ^= 0x01
            decode_err(bytes(mutated), 64)
            ok()

    # Named metadata errors, each built from the crc32 hello Stream.
    base = bytearray(streams["crc32"])
    offsets = hello_offsets("crc32")

    def expect_err(blob: bytearray, name: str) -> None:
        decode_err(bytes(blob), 64, name)
        ok()

    bad = bytearray(base)
    bad[0] ^= 0x01
    expect_err(bad, "BadMagic")
    bad = bytearray(base)
    recompute_header_flags(bad, b"\x01\x01")
    expect_err(bad, "BadStreamFlags")
    bad = bytearray(base)
    recompute_header_flags(bad, b"\x00\x11")
    expect_err(bad, "BadStreamFlags")
    bad = bytearray(base)
    recompute_header_flags(bad, b"\x00\x02")
    expect_err(bad, "UnsupportedCheck")
    bad = bytearray(base)
    bad[8] ^= 0x01
    expect_err(bad, "WrongStreamHeaderChecksum")
    footer = offsets["footer_start"]
    bad = bytearray(base)
    bad[footer] ^= 0x01
    expect_err(bad, "WrongStreamFooterChecksum")
    bad = bytearray(base)
    bad[footer + 10] ^= 0x01
    expect_err(bad, "BadFooterMagic")
    bad = bytearray(base)
    backward = int.from_bytes(bad[footer + 4 : footer + 8], "little")
    bad[footer + 4 : footer + 8] = (backward + 1).to_bytes(4, "little")
    payload = bytes(bad[footer + 4 : footer + 10])
    bad[footer : footer + 4] = (zlib.crc32(payload) & 0xFFFFFFFF).to_bytes(4, "little")
    expect_err(bad, "BadBackwardSize")
    # Block Header CRC32, then a reserved Block Flags bit with a fresh CRC32.
    bad = bytearray(base)
    bad[23] ^= 0x01
    expect_err(bad, "WrongBlockHeaderChecksum")
    bad = bytearray(base)
    bad[13] |= 0x04
    hdr_crc = zlib.crc32(bytes(bad[12:20])) & 0xFFFFFFFF
    bad[20:24] = hdr_crc.to_bytes(4, "little")
    expect_err(bad, "BadBlockHeader")
    # Block Check byte: WrongChecksum, distinct from the metadata CRCs.
    bad = bytearray(base)
    bad[offsets["check_start"]] ^= 0x01
    expect_err(bad, "WrongChecksum")
    # Block Padding: a nonzero byte after the compressed data.
    bad = bytearray(base)
    bad[offsets["check_start"] - 1] = 0x01
    expect_err(bad, "BadPadding")
    # Index CRC32 (the hello Index's content is 4 bytes, so its CRC is the
    # last four bytes and there is no padding).
    index_start = offsets["index_start"]
    bad = bytearray(base)
    bad[index_start + 7] ^= 0x01
    expect_err(bad, "WrongIndexChecksum")
    # Index Padding: the empty Stream's Index is `00 00 00 00` + CRC32; set
    # one padding byte nonzero and refresh the CRC32.
    bad = bytearray(streams["empty_crc32"])
    bad[14] = 0x01
    body = bytes(bad[12:16])
    bad[16:20] = (zlib.crc32(body) & 0xFFFFFFFF).to_bytes(4, "little")
    expect_err(bad, "BadPadding")

    # Trailing Stream Padding: one-shot ignores it, stream-all accepts whole
    # four-byte groups and refuses partial ones and garbage.
    for pad in (0, 4, 8):
        framed = crc32_stream + b"\x00" * pad
        if decode_ok(framed, 64) != b"Hello\nWorld!\n":
            raise AssertionError("one-shot trailing padding mismatch")
        if reader_ok("stream-all", framed, DICT_8M) != b"Hello\nWorld!\n":
            raise AssertionError("stream-all padding mismatch")
        ok()
    for pad in (1, 2, 3, 5):
        reader_err("stream-all", crc32_stream + b"\x00" * pad, DICT_8M)
        ok()
    reader_err("stream-all", crc32_stream + b"junk", DICT_8M)
    ok()


# ---------------------------------------------------------------------------
# Encoder rows: our encode -> references decode.
# ---------------------------------------------------------------------------

# CRC-64/XZ (reflected polynomial, complement in/out) for the Check field
# check; liblzma also verifies it through Python's LZMADecompressor.
def _make_crc64_table() -> list[int]:
    poly = 0xC96C5795D7870F42
    table = []
    for i in range(256):
        crc = i
        for _ in range(8):
            crc = (crc >> 1) ^ (poly if crc & 1 else 0)
        table.append(crc)
    return table


CRC64_TABLE = _make_crc64_table()


def crc64_xz(data: bytes) -> int:
    crc = 0xFFFFFFFFFFFFFFFF
    for byte in data:
        crc = (crc >> 8) ^ CRC64_TABLE[(crc ^ byte) & 0xFF]
    return crc ^ 0xFFFFFFFFFFFFFFFF


def our_encode(data: bytes, level: int, check: str) -> bytes:
    """Run our one-shot encoder through the harness."""
    return common.harness_output(harness, "encode", data, str(level), check)


def py_decode_single(stream: bytes) -> bytes:
    """Decode one .xz Stream with Python's LZMADecompressor (not the
    multi-stream lzma.decompress wrapper) and require the exact boundary."""
    decomp = lzma.LZMADecompressor(format=lzma.FORMAT_XZ)
    out = decomp.decompress(stream)
    if not decomp.eof:
        raise AssertionError("python lzma: stream did not reach end-of-stream")
    if decomp.unused_data:
        raise AssertionError(f"python lzma: {len(decomp.unused_data)} trailing bytes")
    return out


def xz_decode_cli(stream: bytes) -> bytes:
    res = run_xz(stream, ["-dc"])
    if res.returncode != 0:
        raise AssertionError(f"xz -dc failed: {res.stderr.decode().strip()}")
    return res.stdout


def read_vli(data: bytes, pos: int) -> tuple[int, int]:
    """Decode one xz-file-format §1.2 VLI, rejecting non-minimal or >9-byte
    encodings; returns (value, bytes consumed)."""
    value = 0
    for i in range(9):
        if pos + i >= len(data):
            raise AssertionError("vli truncated")
        byte = data[pos + i]
        value |= (byte & 0x7F) << (7 * i)
        if not (byte & 0x80):
            if byte == 0 and i > 0:
                raise AssertionError("non-minimal vli")
            return value, i + 1
    raise AssertionError("vli longer than nine bytes")


def lzma2_prop_dict_size(props: int) -> int:
    if props & 0xC0:
        raise AssertionError("LZMA2 reserved prop bits set")
    code = props & 0x3F
    if code > 40:
        raise AssertionError("LZMA2 dictionary code above 40")
    if code == 40:
        return 0xFFFFFFFF
    return (2 | (code & 1)) << (code // 2 + 11)


def check_field(check_name: str, plain: bytes) -> bytes:
    if check_name == "none":
        return b""
    if check_name == "crc32":
        return (zlib.crc32(plain) & 0xFFFFFFFF).to_bytes(4, "little")
    if check_name == "crc64":
        return crc64_xz(plain).to_bytes(8, "little")
    if check_name == "sha256":
        return hashlib.sha256(plain).digest()
    raise AssertionError(f"unknown check {check_name}")


def verify_structure(stream: bytes, check_name: str, plain: bytes) -> dict:
    """Independently parse an .xz Stream emitted by our encoder: Stream
    Header/Flags/CRC32, the minimal 12-byte Block Header, the LZMA2 chunk
    control stream (control bytes, sizes, reset modes, properties, end
    marker), Block Padding, the Check field value, the one-record Index, and
    the Footer. Returns a summary dict for the ratio report."""
    if len(stream) % 4 != 0:
        raise AssertionError("file size is not a multiple of four")
    if len(stream) < 32:
        raise AssertionError("stream shorter than 32 bytes")
    if stream[0:6] != b"\xfd7zXZ\x00":
        raise AssertionError("bad Stream Header Magic Bytes")
    flags = stream[6:8]
    want_id = CHECK_IDS[check_name]
    if flags[0] != 0 or (flags[1] & 0xF0) != 0:
        raise AssertionError("bad Stream Flags reserved bits")
    if (flags[1] & 0x0F) != want_id:
        raise AssertionError(f"Stream Flags Check ID {flags[1] & 0xF:#x} != {want_id:#x}")
    if int.from_bytes(stream[8:12], "little") != (zlib.crc32(flags) & 0xFFFFFFFF):
        raise AssertionError("bad Stream Header CRC32")
    pos = 12
    if stream[pos] == 0x00:
        # Zero-Block Stream: empty Index immediately after the header.
        if plain != b"":
            raise AssertionError("zero-Block Stream for non-empty input")
        index_start = pos
        count, n = read_vli(stream, pos + 1)
        if count != 0:
            raise AssertionError("empty Stream has Index records")
        pos = pos + 1 + n
        pad = (4 - ((pos - index_start) % 4)) % 4
        if any(stream[pos : pos + pad]):
            raise AssertionError("nonzero Index Padding")
        pos += pad
        if int.from_bytes(stream[pos : pos + 4], "little") != (
            zlib.crc32(stream[index_start:pos]) & 0xFFFFFFFF
        ):
            raise AssertionError("bad Index CRC32")
        pos += 4
        index_size = pos - index_start
        if len(stream) != pos + 12:
            raise AssertionError("trailing bytes after Stream Footer")
        footer = stream[pos : pos + 12]
        if int.from_bytes(footer[0:4], "little") != (
            zlib.crc32(footer[4:10]) & 0xFFFFFFFF
        ):
            raise AssertionError("bad Stream Footer CRC32")
        if (int.from_bytes(footer[4:8], "little") + 1) * 4 != index_size:
            raise AssertionError("bad Backward Size")
        if footer[8:10] != flags:
            raise AssertionError("footer Stream Flags differ from header")
        if footer[10:12] != b"YZ":
            raise AssertionError("bad Stream Footer Magic Bytes")
        return {"blocks": 0, "chunks": 0, "check_size": CHECK_SIZES[check_name]}

    # Non-empty: one minimal 12-byte Block Header (size byte 0x02, flags 0).
    if stream[pos] != 0x02:
        raise AssertionError(f"Block Header size byte {stream[pos]:#x}, wanted 0x02")
    header_len = 12
    header = stream[pos : pos + header_len]
    if int.from_bytes(header[8:12], "little") != (
        zlib.crc32(header[0:8]) & 0xFFFFFFFF
    ):
        raise AssertionError("bad Block Header CRC32")
    if header[1] != 0:
        raise AssertionError(f"Block Flags {header[1]:#x}, wanted 0x00")
    if header[2] != 0x21 or header[3] != 0x01:
        raise AssertionError("Block filter is not one LZMA2 filter with one property byte")
    dict_size = lzma2_prop_dict_size(header[4])
    if any(header[5:8]):
        raise AssertionError("nonzero Block Header Padding")
    pos += header_len

    compressed_start = pos
    need_dict_reset = True
    need_props = True
    chunks = 0
    uncompressed_total = 0
    while True:
        if pos >= len(stream):
            raise AssertionError("LZMA2 chunk stream truncated")
        control = stream[pos]
        pos += 1
        if control == 0x00:
            break
        if control in (0x01, 0x02):
            if control == 0x01:
                need_dict_reset = False
                need_props = True
            elif need_dict_reset:
                raise AssertionError("uncompressed chunk before dictionary reset")
            if pos + 2 > len(stream):
                raise AssertionError("uncompressed chunk size truncated")
            usz = int.from_bytes(stream[pos : pos + 2], "big") + 1
            pos += 2
            if usz > 65536:
                raise AssertionError("uncompressed chunk over 64 KiB")
            if pos + usz > len(stream):
                raise AssertionError("uncompressed chunk payload truncated")
            pos += usz
            uncompressed_total += usz
            chunks += 1
            continue
        if control < 0x80:
            raise AssertionError(f"reserved LZMA2 control {control:#x}")
        mode = (control >> 5) & 3
        if pos + 4 > len(stream):
            raise AssertionError("LZMA chunk header truncated")
        usz = (((control & 0x1F) << 16) | int.from_bytes(stream[pos : pos + 2], "big")) + 1
        pos += 2
        csz = int.from_bytes(stream[pos : pos + 2], "big") + 1
        pos += 2
        if mode == 3:
            need_dict_reset = False
            need_props = False
        elif mode == 2:
            if need_dict_reset:
                raise AssertionError("LZMA chunk before dictionary reset")
            need_props = False
        elif need_dict_reset or need_props:
            raise AssertionError("LZMA chunk without required dictionary reset/props")
        if mode >= 2:
            if pos >= len(stream):
                raise AssertionError("LZMA chunk properties truncated")
            props = stream[pos]
            pos += 1
            if props >= 225:
                raise AssertionError("LZMA properties byte >= 225")
            lc = props % 9
            rest = props // 9
            lp = rest % 5
            pb = rest // 5
            if lc > 4 or lp > 4 or lc + lp > 4 or pb > 4:
                raise AssertionError("LZMA properties outside the LZMA2 range")
            if props != 0x5D:
                raise AssertionError(f"LZMA properties {props:#x}, wanted 0x5D")
        if usz > 65536:
            raise AssertionError("our encoder emitted a chunk over 64 KiB")
        if csz > 65536 or pos + csz > len(stream):
            raise AssertionError("LZMA chunk compressed payload bad")
        pos += csz
        uncompressed_total += usz
        chunks += 1
    if uncompressed_total != len(plain):
        raise AssertionError(
            f"LZMA2 chunks yield {uncompressed_total} bytes, input {len(plain)}"
        )
    compressed_len = pos - compressed_start
    content = header_len + compressed_len
    pad = (4 - content % 4) % 4
    if any(stream[pos : pos + pad]):
        raise AssertionError("nonzero Block Padding")
    pos += pad
    check_size = CHECK_SIZES[check_name]
    if stream[pos : pos + check_size] != check_field(check_name, plain):
        raise AssertionError("Block Check field does not match the input")
    pos += check_size
    unpadded = header_len + compressed_len + check_size
    index_start = pos
    if stream[pos] != 0x00:
        raise AssertionError("missing Index Indicator")
    count, n = read_vli(stream, pos + 1)
    if count != 1:
        raise AssertionError(f"Index record count {count}, wanted 1")
    pos += 1 + n
    rec_unpadded, n1 = read_vli(stream, pos)
    pos += n1
    rec_uncompressed, n2 = read_vli(stream, pos)
    pos += n2
    if rec_unpadded != unpadded or rec_uncompressed != len(plain):
        raise AssertionError("Index record sizes differ from the Block")
    pad = (4 - ((pos - index_start) % 4)) % 4
    if any(stream[pos : pos + pad]):
        raise AssertionError("nonzero Index Padding")
    pos += pad
    if int.from_bytes(stream[pos : pos + 4], "little") != (
        zlib.crc32(stream[index_start:pos]) & 0xFFFFFFFF
    ):
        raise AssertionError("bad Index CRC32")
    pos += 4
    index_size = pos - index_start
    if len(stream) != pos + 12:
        raise AssertionError("trailing bytes after Stream Footer")
    footer = stream[pos : pos + 12]
    if int.from_bytes(footer[0:4], "little") != (
        zlib.crc32(footer[4:10]) & 0xFFFFFFFF
    ):
        raise AssertionError("bad Stream Footer CRC32")
    if (int.from_bytes(footer[4:8], "little") + 1) * 4 != index_size:
        raise AssertionError("bad Backward Size")
    if footer[8:10] != flags:
        raise AssertionError("footer Stream Flags differ from header")
    if footer[10:12] != b"YZ":
        raise AssertionError("bad Stream Footer Magic Bytes")
    return {
        "blocks": 1,
        "chunks": chunks,
        "dict_size": dict_size,
        "check_size": check_size,
    }


def expect_encode(data: bytes, level: int, check: str) -> bytes:
    """Our encoder's Stream must satisfy the independent structure parser,
    decode byte-exact with the xz CLI, Python LZMADecompressor, and our
    one-shot decoder and streaming Reader, and stay inside
    maxCompressedLength."""
    stream = our_encode(data, level, check)
    bound = 32 if not data else len(data) + 5 * ((len(data) + 65535) // 65536) + 128
    if len(stream) > bound:
        raise AssertionError(f"stream {len(stream)} exceeds bound {bound}")
    verify_structure(stream, check, data)
    if py_decode_single(stream) != data:
        raise AssertionError("python LZMADecompressor bytes differ")
    if xz_decode_cli(stream) != data:
        raise AssertionError("xz CLI bytes differ")
    if decode_ok(stream, len(data)) != data:
        raise AssertionError("our one-shot decode differs")
    if reader_ok("stream-one", stream, DICT_8M) != data:
        raise AssertionError("our streaming Reader differs")
    ok()
    return stream


def encode_rows() -> None:
    """Encode levels 0-3 over the oracle shapes, the Check matrix, and the
    64 KiB chunk boundary ladder up to 1 MiB."""
    shapes = {**common.SHAPES, "hello": b"Hello\nWorld!\n"}
    # Levels 0-3 over every oracle shape (crc64, the default).
    for name, data in shapes.items():
        for level in range(4):
            expect_encode(data, level, "crc64")
    # The Check matrix over empty, text, random, and hello at level 1.
    for check in CHECK_IDS:
        for name in ("empty", "text", "random", "hello"):
            expect_encode(shapes[name], 1, check)
    # Boundary sizes around the 64 KiB chunk cap and up to 1 MiB, built from
    # a deterministic mixed text/runs generator, plus incompressible random.
    boundary_sizes = [
        0,
        1,
        2,
        3,
        63,
        64,
        65,
        127,
        128,
        129,
        65535,
        65536,
        65537,
        131072,
        1048576,
    ]
    pattern = (b"the quick brown fox jumps over the lazy dog. " + b"0123456789")
    for size in boundary_sizes:
        data = (pattern * (size // len(pattern) + 1))[:size]
        expect_encode(data, 1, "crc64")
    for size in (65536, 65537, 1048576):
        data = (pattern * (size // len(pattern) + 1))[:size]
        for level in range(4):
            expect_encode(data, level, "crc64")
    rng = random.Random(20261220)
    for size in (65536, 1048576):
        data = bytes(rng.randrange(256) for _ in range(size))
        expect_encode(data, 1, "crc64")


def word_text(length: int) -> bytes:
    """A deterministic random-word text shape, for the ratio report: a
    seeded 2,000-word vocabulary of 2-12 letter words drawn repeatedly."""
    rng = random.Random(20261220)
    vocab = [
        bytes(rng.choice(b"abcdefghijklmnopqrstuvwxyz") for _ in range(rng.randint(2, 12)))
        for _ in range(2000)
    ]
    parts = []
    total = 0
    while total < length:
        word = rng.choice(vocab)
        parts.append(word)
        total += len(word) + 1
    return b" ".join(parts)[:length]


def encode_ratio_report() -> None:
    """Measure our levels 0-3 against xz -0..-3 (and -6 for context) on the
    oracle shapes and the word-text shape; print the sizes and a coarse
    class-band assertion (the class pin, not byte parity)."""
    shapes = {**common.SHAPES, "word text (1.28 MB)": word_text(1_275_346)}
    print(
        "xz-oracle encode ratio (crc64; bytes; ours L0-L3 vs xz -0..-3, xz -6):"
    )
    for name, data in shapes.items():
        if not data:
            continue
        sizes = [len(our_encode(data, level, "crc64")) for level in range(4)]
        ref = [
            len(
                run_xz(
                    data, ["--format=xz", "--check=crc64", "-T1", f"-{level}", "-c"]
                ).stdout
            )
            for level in range(4)
        ]
        xz6 = len(
            run_xz(data, ["--format=xz", "--check=crc64", "-T1", "-6", "-c"]).stdout
        )
        line = f"  {name}: input={len(data)} ours={sizes} xz={ref} xz6={xz6}"
        print(line)
        for level in range(4):
            # Class pin sanity band: no more than 25% or 64 bytes larger than
            # the matching xz fast preset on any shape.
            limit = ref[level] + max(ref[level] // 4, 64)
            if sizes[level] > limit:
                raise AssertionError(
                    f"{name} level {level}: ours {sizes[level]} > class band {limit}"
                )
            ok()


def main() -> None:
    check_matrix()
    property_corners()
    structure_rows()
    fixture_rows()
    corruption_battery()
    encode_rows()
    encode_ratio_report()
    print(f"xz-oracle: {rows} rows passed")


if __name__ == "__main__":
    main()
