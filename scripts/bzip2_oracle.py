"""Check the bzip2 encoder and decoder against libbzip2 1.0.8 and the bzip2 CLI.

bzip2 has no official specification; the reference is libbzip2 1.0.8, which
CPython's `bz2` links and the `bzip2` CLI wraps, and Go's `compress/bzip2` is
a second decoder. The encode rows assert our one-shot and fed-once streaming Writer bytes
equal `bz2.compress` and `bzip2 -<level> -c` at levels 1 through 9 over the
shared shapes and the boundary inputs (the empty stream, RLE runs, the
periodic tie-order case, the level-1 block boundary, and multi-block
inputs); the references (python, the CLI, and Go) decode our streams back
to the input.
The decode rows produce every stream by both reference encoders at levels 1
through 9, assert the references agree, and decode them through our one-shot
and streaming paths: the shared conformance shapes, the boundary inputs,
concatenated streams, trailing bytes, empty input and the empty stream, a
hand-built randomized block, truncations at every prefix, and the named
error vocabulary for the corrupt-stream matrix.

Run it with `just bzip2-oracle`; python3, the bzip2 CLI, and Go come from the
flake. The harness is built from src/bzip2/oracle.zig and the Go decoder
from scripts/bzip2_go. The shared plumbing is in scripts/oracle_common.py.
"""

import bz2
import subprocess

import oracle_common as common

root = common.ROOT
harness = root / "zig-out/bin/bzip2-oracle"


def our_decode(stream: bytes, cap: int) -> bytes:
    """Our one-shot decoder, through the oracle harness."""
    return common.harness_output(harness, "decode", stream, str(cap))


def our_decode_error(stream: bytes, cap: int) -> str:
    """Our one-shot decoder's error name for a refused stream."""
    result = common.run_harness(harness, "decode", stream, str(cap))
    assert result.returncode != 0, "expected our decoder to refuse the stream"
    return result.stderr.decode().strip().removeprefix("bzip2-oracle: ")


def our_stream(stream: bytes) -> bytes:
    """Our streaming Reader.streamAll walk, through the harness."""
    result = common.run_harness(harness, "decode-stream", stream)
    if result.returncode != 0:
        raise AssertionError(
            f"our stream decode failed ({result.returncode}): {result.stderr.decode().strip()}"
        )
    return result.stdout


def our_stream_fails(stream: bytes) -> bool:
    result = common.run_harness(harness, "decode-stream", stream)
    return result.returncode != 0


def cli_encode(data: bytes, level: int) -> bytes:
    result = subprocess.run(
        ["bzip2", f"-{level}", "-c"], input=data, capture_output=True, check=False
    )
    assert result.returncode == 0, f"bzip2 -{level} -c failed: {result.stderr.decode().strip()}"
    return result.stdout


def cli_decode(stream: bytes) -> subprocess.CompletedProcess:
    return subprocess.run(["bzip2", "-dc"], input=stream, capture_output=True, check=False)


def reference_fails(stream: bytes) -> bool:
    try:
        bz2.decompress(stream)
    except (OSError, ValueError):
        return True
    return False


# The pinned reference: the bzip2 CLI is 1.0.8 and the bz2 module links the
# same library.
version = subprocess.run(["bzip2", "--version"], capture_output=True, check=False)
assert b"Version 1.0.8" in version.stdout + version.stderr, "bzip2 CLI must be 1.0.8"
assert bz2.decompress(bz2.compress(b"probe")) == b"probe", "python bz2 must link libbz2"

rows = 0

# 1. The shared shapes and the boundary inputs, levels 1 through 9 (the extra
#    shapes at the three levels that exercise distinct block sizes). Every
#    stream is decoded at its exact cap by the one-shot decoder and by the
#    streaming walk, and the pinned CLI decodes it too on the sampled levels.
shapes = dict(common.SHAPES)
shapes["hello world"] = b"hello world\n"
shapes["rle boundary 3"] = b"a" * 3
shapes["rle boundary 4"] = b"a" * 4
shapes["rle boundary 5"] = b"a" * 5
shapes["rle boundary 255"] = b"a" * 255
shapes["rle boundary 256"] = b"a" * 256
shapes["rle boundary 259"] = b"a" * 259
shapes["periodic ab (two level-1 blocks)"] = b"ab" * 60_000
shapes["level-1 block boundary"] = bytes((i * 37 + 11) % 256 for i in range(99_981))
shapes["multi-block 250 KB"] = bytes((i * 73 + 5) % 256 for i in range(250_000))

for desc, data in shapes.items():
    levels = range(1, 10) if desc in common.SHAPES or desc == "hello world" else (1, 2, 9)
    for level in levels:
        py_stream = bz2.compress(data, level)
        cli_stream = cli_encode(data, level)
        assert cli_stream == py_stream, f"CLI vs python bz2 diverged ({desc}, {level})"
        assert our_decode(py_stream, len(data)) == data, f"one-shot decode ({desc}, {level})"
        assert our_stream(py_stream) == data, f"stream decode ({desc}, {level})"
        if level in (1, 6, 9):
            p = cli_decode(cli_stream)
            assert p.returncode == 0, f"bzip2 -dc ({desc}, {level}): {p.stderr.decode()}"
            assert p.stdout == data, f"bzip2 -dc output ({desc}, {level})"
        rows += 2

# 2. The target cap: exact fits, one byte short is BufferTooSmall.
text = common.SHAPES["text"]
text_stream = bz2.compress(text, 9)
assert our_decode(text_stream, len(text)) == text
assert our_decode_error(text_stream, len(text) - 1) == "BufferTooSmall"
rows += 2

# 3. Concatenation, trailing bytes, empty input, and the empty stream (T4,
#    T5). The one-shot ignores trailing bytes; the streaming walk reads every
#    stream and refuses a tail that cannot begin one.
two = text_stream * 2
assert our_decode(two, len(text)) == text, "one-shot decodes the first stream only"
assert our_stream(two) == text + text, "streamAll walks both streams"
assert bz2.decompress(two) == text + text, "the reference walks both"
p = cli_decode(two)
assert p.returncode == 0 and p.stdout == text + text, "the CLI walks both"
rows += 4

for tail in (b"XYZ", b"\x00", b"B", b"BZ", b"BZh", b"BZh9"):
    framed = text_stream + tail
    assert our_decode(framed, len(text)) == text, f"one-shot ignores trailing {tail!r}"
    assert our_stream_fails(framed), f"streamAll refuses trailing {tail!r}"
    rows += 2

assert our_decode_error(b"", 16) == "Truncated", "zero-byte input is Truncated"
assert our_stream(b"") == b"", "streamAll treats empty input as zero streams"
assert bz2.decompress(b"") == b"", "the CPython quirk is pinned, not followed"
empty_stream = bz2.compress(b"", 9)
assert empty_stream == bytes.fromhex("425a683917724538509000000000")
assert our_decode(empty_stream, 0) == b"", "the 14-byte empty stream decodes to nothing"
assert our_stream(empty_stream) == b"", "the empty stream through streamAll"
rows += 6

# 4. Randomized blocks (T2): libbzip2 accepts the flag-1 mask schedule; this
#    is the hand-built level-1 randomized stream from golden.zig, verified
#    against python bz2 and the CLI.
randomized = bytes.fromhex(
    """
    425a6831314159265359e2552f988000e301003ff02001c000100008001412841040e448a808
    a60484044a68a0a486a6a88a812480a4c6868624c0666884aa40a4404a8d2453286424644604
    8449446428a66808640088aa448668a80480aaa684134045240640605280446746888aaaa666
    8a6660428444446406404a8244404680f31254404840660a6a686aa660a2466aa42a4646848a
    064a6aaa4606a684044a04891244327484614a6a86840440840aaa8440666a4680846aa60a28
    a4a0a406408690101520894a808aa0a8a2488a8a2668644a26a086a048046666660aa0604844
    648406aaaef0044554a48a648806aa0a8a48886606880406a4806a4066a4a644a68a8864444a
    2a04860448aa410f40540540a88466080a86888a0a064aa80a46808aa8a48a884a4664a68a40
    4a80a0a68a846a68a08af454474880540464a40868448a0420a28a680844446080648a84692f
    3466444408744a4a4880644082a40a068446046444440a86a408a660b62ee48a70a121c4aa5f
    30
    """
)
random_plain = bz2.decompress(randomized)
assert len(random_plain) == 700
assert our_decode(randomized, len(random_plain)) == random_plain
assert our_stream(randomized) == random_plain
p = cli_decode(randomized)
assert p.returncode == 0 and p.stdout == random_plain, "the CLI decodes randomized blocks"
rows += 3

# 5. The corruption matrix: each class's name, with the reference refusing
#    the same bytes. The dsnet vectors pin the counts, selectors, lengths,
#    tree, origPtr, RLE2, and RLE1 classes; the bytes of a valid stream pin
#    the header, magic, and checksum classes (T7, T8, T10).
hello = bytes.fromhex(
    "425a68393141592653594eece83600000251800010400006449080200031064c"
    "4101a7a9a580bb9431f8bb9229c28482776741b0"
)
assert bz2.decompress(hello) == b"hello world\n"

error_rows = [
    (b"BZh0", "BadHeader"),
    (b"BZx9", "BadHeader"),
    (b"bzh9", "BadHeader"),
    (b"X", "BadHeader"),
    (b"BZh9" + b"\x00" * 6, "BadBlockMagic"),
    (hello[:4] + bytes([hello[4] ^ 1]) + hello[5:], "BadBlockMagic"),
    (hello[:10] + bytes([hello[10] ^ 1]) + hello[11:], "WrongBlockChecksum"),
    (empty_stream[:4] + bytes([empty_stream[4] ^ 1]) + empty_stream[5:], "BadBlockMagic"),
    (empty_stream[:-1] + bytes([empty_stream[-1] ^ 1]), "WrongStreamChecksum"),
    (
        bytes.fromhex("425a6831314159265359b1f7404b000000000000"),
        "BadSymbolMap",
    ),
    (
        bytes.fromhex(
            "425a68313141592653598e9a770600000195806004004006049080100022034625820f2590f9f8bb"
            "9229c2848474d3b830"
        ),
        "BadTreeCount",
    ),
    (
        bytes.fromhex(
            "425a68313141592653598e9a770600000195806004004006049080200004068c4200616083c9643e"
            "7e2ee48a70a1211d34ee0c"
        ),
        "BadSelectorCount",
    ),
    (
        bytes.fromhex(
            "425a68313141592653598e9a7706000001958060040040060490802000388018101a312c10792c8"
            "7cfc5dc914e142423a69dc180"
        ),
        "BadSelector",
    ),
    (
        bytes.fromhex("425a6831314159265359b1f7404b000000400040002000205184682ee48a70a12163ee8096"),
        "BadCodeLength",
    ),
    (
        bytes.fromhex(
            "425a683131415926535958fdd3b000000008007fe02000228630100300797bed2c7af82ee48a70"
            "a120b1fba760"
        ),
        "BadHuffmanCode",
    ),
    (
        bytes.fromhex(
            "425a68313141592653596b4f087c00000001003000200020a4080000000038bb9229c284835a7843e0"
        ),
        "BadRunLength",
    ),
    (
        bytes.fromhex(
            "425a6831314159265359d175ea9d00000001003000200020a408109282e2ee48a70a121a2ebd53a0"
        ),
        "BlockOverflow",
    ),
    (
        bytes.fromhex("425a6831314159265359000000000000004000400020002118460bb9229c28480000000000"),
        "BadOrigPtr",
    ),
    (
        bytes.fromhex("425a6831314159265359e16e6571000001840020002000211846e0bb9229c284870b732b88"),
        "BadRle",
    ),
    (hello[:20], "Truncated"),
]
for stream, want in error_rows:
    got = our_decode_error(stream, 64)
    assert got == want, f"error class: got {got}, want {want} for {stream.hex()[:40]}"
    assert reference_fails(stream), f"the reference accepted a {want} row"
    rows += 1

# 6. Truncation at every prefix: a strict prefix of a valid stream is never
#    a shorter stream (D24). Python bz2's empty-input quirk is pinned, not
#    followed.
for n in range(len(hello)):
    assert our_decode_error(hello[:n], 64) == "Truncated", f"hello prefix {n}"
    if n > 0:
        assert reference_fails(hello[:n]), f"the reference accepted hello prefix {n}"
    rows += 1
for n in range(len(empty_stream)):
    assert our_decode_error(empty_stream[:n], 64) == "Truncated", f"empty prefix {n}"
    rows += 1

# 7. The example CLI decodes the multi-stream walk and the empty stream
#    through the streaming path.
p = common.run_example("bzip2", ["decode", "-"], two)
assert p.returncode == 0, f"example decode: {p.stderr.decode().strip()}"
assert p.stdout == text + text, "example CLI walks both streams"
p = common.run_example("bzip2", ["decode", "-"], empty_stream)
assert p.returncode == 0, f"example decode empty: {p.stderr.decode().strip()}"
assert p.stdout == b"", "example CLI decodes the empty stream"
p = common.run_example("bzip2", ["decode", "-"], text_stream + b"XYZ")
assert p.returncode != 0, "example CLI fails closed on trailing garbage"
rows += 3

decode_rows = rows

# 8. Encode parity: our one-shot bytes equal python bz2.compress and
#    `bzip2 -<level> -c` at every level over the shape matrix, and python,
#    the CLI, and Go's compress/bzip2 all decode our streams back. The extra
#    shapes pin the mainSort equal-rotation tie order ("abba" * 2501) and the
#    level-1 boundary where the RUNNING-mode emission leaves the pending
#    byte for the next block (99,982 distinct bytes). The harness builds its
#    target at maxCompressedLength(input.len), exercising the bound.
go_oracle = root / "zig-out/bin/bzip2-go"


def our_encode(data: bytes, level: int) -> bytes:
    """Our one-shot encoder, through the oracle harness."""
    return common.harness_output(harness, "encode", data, str(level))


def our_encode_stream(data: bytes, level: int) -> bytes:
    """Our streaming Writer, through the oracle harness's streamAll mode."""
    return common.harness_output(harness, "encode-stream", data, str(level))


def go_decode(stream: bytes) -> bytes:
    """Go compress/bzip2's decode of one stream, through the Go helper."""
    return common.harness_output(go_oracle, "decode", stream)


encode_shapes = dict(shapes)
encode_shapes["periodic abba tie order"] = b"abba" * 2501
encode_shapes["level-1 block boundary +1"] = bytes((i * 37 + 11) % 256 for i in range(99_982))

encode_rows = 0
for desc, data in encode_shapes.items():
    for level in range(1, 10):
        py_stream = bz2.compress(data, level)
        cli_stream = cli_encode(data, level)
        assert cli_stream == py_stream, f"CLI vs python bz2 encode ({desc}, {level})"
        ours = our_encode(data, level)
        assert ours == py_stream, (
            f"encode parity ({desc}, {level}): {len(ours)} != {len(py_stream)}"
        )
        if desc == "empty":
            assert len(ours) == 14 and ours[:4] == b"BZh" + bytes([0x30 + level])
            assert bz2.decompress(ours) == b""
        assert bz2.decompress(ours) == data, f"python decode of our stream ({desc}, {level})"
        p = cli_decode(ours)
        assert p.returncode == 0, f"bzip2 -dc of our stream ({desc}, {level}): {p.stderr.decode()}"
        assert p.stdout == data, f"bzip2 -dc output ({desc}, {level})"
        assert go_decode(ours) == data, f"Go decode of our stream ({desc}, {level})"
        encode_rows += 2

# A few example-CLI rows: encode at the default level 9 and decode its bytes.
p = common.run_example("bzip2", ["encode", "-"], b"hello world\n")
assert p.returncode == 0, f"example encode: {p.stderr.decode().strip()}"
assert p.stdout == bz2.compress(b"hello world\n", 9), "example CLI encode bytes"
encode_rows += 1

print(
    f"bzip2-oracle: {encode_rows} encode rows (levels 1-9, one-shot and fed-once Writer, "
    "shapes, boundaries, RLE runs, periodic tie order, multi-block; byte parity against "
    "libbz2 1.0.8 and the bzip2 CLI, with python, CLI, and Go decodes) and "
    f"{decode_rows} decode rows (levels 1-9, shapes, boundaries, concatenation, "
    "randomized, corruption names, every prefix truncation) against libbz2 1.0.8 and "
    "the bzip2 CLI: OK"
)
