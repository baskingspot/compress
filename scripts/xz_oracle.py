"""Check the xz decoder against the reference xz CLI and Python's lzma module.

Decode rows only (the encoder is a later change): every stream the reference
encoders produce must decode byte-exact through our one-shot
`decode.decompress` and the streaming `Reader` (`streamOne` and `streamAll`).
The matrix covers the reference shapes at presets and across the Check types,
Python `lzma` preset and LZMA2 property corners, multi-Block and multi-Stream
files with four-byte Stream Padding, the curated XZ Utils 5.8.4 `tests/files`
fixtures committed under `src/xz/testdata/`, and a corruption/truncation
battery that pins named errors at the harness boundary.

The harness is `src/xz/oracle.zig` (built by `zig build xz-oracle-harness` as
`zig-out/bin/xz-oracle`); the shared plumbing is `scripts/oracle_common.py`.
The xz CLI and Python's `lzma` come from the devshell. Run it with
`just xz-oracle`.
"""

import base64
import lzma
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


def main() -> None:
    check_matrix()
    property_corners()
    structure_rows()
    fixture_rows()
    corruption_battery()
    print(f"xz-oracle: {rows} rows passed")


if __name__ == "__main__":
    main()
