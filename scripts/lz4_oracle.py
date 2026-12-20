"""Check LZ4 blocks, frames, and HC levels against the reference implementations.

Raw-block rows: pierrec/lz4 (Go), liblz4, and lz4_flex in both directions over
empty and tiny inputs, compressible, random, and two-symbol data, and the
13-byte, 16-KiB, and 64-KiB boundaries, plus the mutation sweep and
hand-composed valid/corrupt rows.

High-compression rows: levels 2-12 of `encode.compressBlockLevel` are
byte-identical to the pinned liblz4 v1.10.0 C seat's `LZ4_compress_HC` over
four shapes and eleven sizes. The Python `lz4` package bundles liblz4 1.9.4,
whose level 2 is fast rather than lz4mid, so the C seat (`scripts/lz4_c`) is
the level-parity pin.

Frame rows: our one-shot frames across the option matrix decode through the
C seat, Python `lz4.frame`, the Go pierrec/lz4 reader, and the Rust lz4_flex
frame reader; reference frames from those seats and the pinned CLI decode
through our harness; independent frames at levels 2-12 match the C seat's
`LZ4F_compressFrame` bytes; concatenated, skippable, trailing, and corrupt
frames pin the flow and refusal policy.

`lz4_flex` is the consumer's interop target. Its block seat holds every block
to this repository's contract: the decoded bytes must be exactly
`decoded_len`, so a short decode counts as a refusal.

Run with `just lz4-oracle`. The harnesses are `zig-out/bin/lz4-oracle`,
`zig-out/bin/lz4-c`, `zig-out/bin/lz4-go`, and `zig-out/bin/lz4-flex`; the
shared plumbing is in `scripts/oracle_common.py`. The `lz4_flex` pin is
`scripts/lz4_flex/Cargo.lock`, which the recipe builds with `cargo build
--locked`.
"""

from __future__ import annotations

import importlib
import os
import random
import struct
import subprocess
import tempfile
import tomllib
from pathlib import Path

import oracle_common as common

# The `lz4` package is a justfile dependency (`uv run --with lz4==4.4.5`).
# The import is dynamic so the repository-wide type check does not need it.
c_block = importlib.import_module("lz4.block")
c_frame = importlib.import_module("lz4.frame")

ROOT = common.ROOT
HARNESS = ROOT / "zig-out/bin/lz4-oracle"
C_SEAT = ROOT / "zig-out/bin/lz4-c"
GO = ROOT / "zig-out/bin/lz4-go"
FLEX = ROOT / "zig-out/bin/lz4-flex"
FLEX_LOCK = ROOT / "scripts/lz4_flex/Cargo.lock"

# The round trips and the mutation sweep share these sizes: the format's
# minimum, the literal and match nibble boundaries, and the 64-KiB segment
# transition, in the three data forms that reach the scan differently.
SIZES = (
    1,
    2,
    4,
    5,
    12,
    13,
    14,
    15,
    16,
    17,
    18,
    19,
    20,
    254,
    255,
    256,
    270,
    4096,
    16 * 1024 - 1,
    16 * 1024,
    16 * 1024 + 1,
    64 * 1024 - 1,
    64 * 1024,
    64 * 1024 + 1,
    128 * 1024,
)

# The exact row count the run must produce: every family is seeded and fixed,
# so a change in coverage edits this constant and nothing shrinks silently.
EXPECTED_ROWS = 10071

# One mutation per base. The sweep's rows are the corpus's blocks times this.
MUTATIONS_PER_BASE = 25

rows = 0


def our_encode(data: bytes) -> bytes:
    return common.harness_output(HARNESS, "encode", data)


def our_decode(block: bytes, decoded_len: int) -> bytes | None:
    result = common.run_harness(HARNESS, "decode", block, str(decoded_len))
    return result.stdout if result.returncode == 0 else None


def run_pair(tool: Path, command: str, first: bytes, second: bytes) -> tuple[bool, bytes, bytes]:
    """One two-file harness command: `first` in, `second` in and out.

    Returns (exit status is 0, `second`'s bytes after the run, stderr). The Go
    and Rust seats take their input and their output or expectation as paths.
    """
    first_fd, first_path = tempfile.mkstemp()
    second_fd, second_path = tempfile.mkstemp()
    try:
        with os.fdopen(first_fd, "wb") as f:
            f.write(first)
        with os.fdopen(second_fd, "wb") as f:
            f.write(second)
        result = subprocess.run(
            [str(tool), command, first_path, second_path],
            capture_output=True,
            check=False,
        )
        return result.returncode == 0, Path(second_path).read_bytes(), result.stderr
    finally:
        Path(first_path).unlink()
        Path(second_path).unlink()


def foreign_encode(tool: Path, data: bytes) -> bytes:
    ok, block, stderr = run_pair(tool, "encode", data, b"")
    if not ok:
        raise SystemExit(f"{tool.name} encode failed on {len(data)} bytes: {stderr!r}")
    return block


def foreign_decode(tool: Path, block: bytes, expected: bytes) -> bool:
    ok, _decoded, _stderr = run_pair(tool, "decode", block, expected)
    return ok


def go_encode(data: bytes) -> bytes:
    return foreign_encode(GO, data)


def go_decode(block: bytes, expected: bytes) -> bool:
    return foreign_decode(GO, block, expected)


def flex_encode(data: bytes) -> bytes:
    return foreign_encode(FLEX, data)


def flex_decode(block: bytes, expected: bytes) -> bool:
    return foreign_decode(FLEX, block, expected)


def record(decoded_len: int, block: bytes) -> bytes:
    """One records-file row: the header both `verdicts` commands read."""
    return struct.pack("<II", decoded_len, len(block)) + block


def verdicts(tool: Path, records: bytes) -> list[str]:
    """One 1/0 line per record, from a harness's batch decode."""
    result = common.run_harness(tool, "verdicts", records)
    if result.returncode != 0:
        raise SystemExit(f"{tool.name} verdicts failed: {result.stderr!r}")
    return result.stdout.decode().split()


def flex_accepts(block: bytes, decoded_len: int) -> bool:
    return verdicts(FLEX, record(decoded_len, block)) == ["1"]


def c_decode(block: bytes, expected: bytes) -> bool:
    try:
        decoded = c_block.decompress(block, uncompressed_size=len(expected))
    except c_block.LZ4BlockError:
        return False
    return decoded == expected


def c_encode(data: bytes, mode: str, level: int) -> bytes:
    if mode == "fast":
        return c_block.compress(data, mode=mode, acceleration=level, store_size=False)
    if mode == "high_compression":
        return c_block.compress(data, mode=mode, compression=level, store_size=False)
    return c_block.compress(data, mode="default", store_size=False)


def check_round_trip(label: str, data: bytes) -> None:
    global rows
    ours = our_encode(data)
    if len(ours) > len(data) + len(data) // 255 + 16:
        raise SystemExit(f"{label}: our block exceeds CompressBlockBound")
    if not go_decode(ours, data):
        raise SystemExit(f"{label}: Go could not decode our block")
    if our_decode(ours, len(data)) != data:
        raise SystemExit(f"{label}: our decoder disagrees with our encoder")
    rows += 2

    # Unconditional: Go's empty-input return is the single zero token, and our
    # decoder rejects the bare empty block, so a reference that stops returning
    # the token fails here, naming the input, instead of losing a row.
    theirs = go_encode(data)
    if our_decode(theirs, len(data)) != data:
        raise SystemExit(f"{label}: our decoder could not decode Go's block")
    rows += 1

    if not c_decode(ours, data):
        raise SystemExit(f"{label}: liblz4 could not decode our block")
    rows += 1
    for mode, level in (
        ("default", 0),
        ("fast", 9),
        ("high_compression", 9),
        ("high_compression", 12),
    ):
        foreign = c_encode(data, mode, level)
        if our_decode(foreign, len(data)) != data:
            raise SystemExit(f"{label}: our decoder rejected liblz4 {mode}/{level}")
        rows += 1

    if our_decode(flex_encode(data), len(data)) != data:
        raise SystemExit(f"{label}: our decoder could not decode lz4_flex's block")
    rows += 1
    if not flex_decode(ours, data):
        raise SystemExit(f"{label}: lz4_flex could not decode our block")
    rows += 1


def corpus() -> list[tuple[str, bytes]]:
    """The label-and-bytes rows the round trips and the mutation sweep share."""
    generated = list(common.SHAPES.items())
    phrase = b"the quick brown fox jumps over the lazy dog. "
    for size in SIZES:
        generated.append((f"text {size}", (phrase * (size // len(phrase) + 1))[:size]))
        generated.append((f"random {size}", random.Random(0xC0FFEE ^ size).randbytes(size)))
        binary_rng = random.Random(0xB1A4 ^ size)
        generated.append(
            (f"two-symbol {size}", bytes(97 + binary_rng.getrandbits(1) for _ in range(size)))
        )
    return generated


def expect_valid(label: str, block: bytes, expected: bytes) -> None:
    global rows
    if our_decode(block, len(expected)) != expected:
        raise SystemExit(f"{label}: valid block was rejected or decoded incorrectly")
    if not flex_accepts(block, len(expected)):
        raise SystemExit(f"{label}: lz4_flex refused a block this decoder accepts")
    rows += 2


def expect_invalid(label: str, block: bytes, decoded_len: int) -> None:
    global rows
    if our_decode(block, decoded_len) is not None:
        raise SystemExit(f"{label}: corrupt block was accepted")
    if flex_accepts(block, decoded_len):
        raise SystemExit(f"{label}: lz4_flex accepted a block this decoder refuses")
    rows += 2


def mutate(block: bytes, rng: random.Random) -> bytes:
    """One deterministic edit of `block`, the fuzz targets' taxonomy in small.

    A bit flip, a replaced byte, a truncation, a dropped byte, or an appended
    byte. Each keeps the base's decoded length, so the mutation is judged
    against the same contract the base's decoders were.
    """
    if not block:
        return b"\x00"
    position = rng.randrange(len(block))
    match rng.randrange(5):
        case 0:
            token = block[position] ^ (1 << rng.randrange(8))
            return block[:position] + bytes([token]) + block[position + 1 :]
        case 1:
            return block[:position] + bytes([rng.randrange(256)]) + block[position + 1 :]
        case 2:
            return block[:position]
        case 3:
            return block[:position] + block[position + 1 :]
        case _:
            return block + bytes([rng.randrange(256)])


def mutation_sweep() -> None:
    """Verdict by verdict, ours against lz4_flex, on the same mutated blocks.

    The bases are the corpus's blocks from both encoders, so the sweep starts
    from what a mixed-version rollout actually puts on the wire. The generator
    is seeded and ordered, so the row set is fixed: a disagreement is a
    finding to read, not a flake.
    """
    global rows
    rng = random.Random(0x17F1E)
    bases: list[tuple[str, bytes, int]] = []
    for label, data in corpus():
        bases.append((f"{label} ours", our_encode(data), len(data)))
        bases.append((f"{label} lz4_flex", flex_encode(data), len(data)))

    edited: list[tuple[str, int, bytes, int]] = []
    records = b""
    for label, block, decoded_len in bases:
        for index in range(MUTATIONS_PER_BASE):
            mutated = mutate(block, rng)
            edited.append((label, index, mutated, decoded_len))
            records += record(decoded_len, mutated)

    ours = verdicts(HARNESS, records)
    theirs = verdicts(FLEX, records)
    if len(ours) != len(edited) or len(theirs) != len(edited):
        raise SystemExit(
            f"mutation sweep: {len(edited)} records, {len(ours)} and {len(theirs)} verdicts"
        )
    for (label, index, mutated, decoded_len), ours_verdict, flex_verdict in zip(
        edited, ours, theirs, strict=True
    ):
        if ours_verdict != flex_verdict:
            raise SystemExit(
                f"{label} mutation {index}: this decoder says {ours_verdict}, "
                f"lz4_flex says {flex_verdict} at decoded length {decoded_len}: "
                f"{mutated.hex()}"
            )
        rows += 1


# ---------------------------------------------------------------------------
# Frame and HC rows
# ---------------------------------------------------------------------------

PHRASE = b"the quick brown fox jumps over the lazy dog. "


def phrase_shape(size: int) -> bytes:
    return (PHRASE * (size // len(PHRASE) + 1))[:size]


def two_symbol_shape(size: int, seed: int) -> bytes:
    rng = random.Random(seed)
    return bytes(97 + rng.getrandbits(1) for _ in range(size))


def our_encode_level(data: bytes, level: int) -> bytes:
    return common.harness_output(HARNESS, "encode-level", data, str(level))


def our_encode_frame(
    data: bytes,
    level: int,
    bsid: int,
    linked: bool,
    block_crc: bool,
    content_crc: bool,
    store_size: bool,
) -> bytes:
    return common.harness_output(
        HARNESS,
        "encode-frame",
        data,
        str(level),
        str(bsid),
        str(int(linked)),
        str(int(block_crc)),
        str(int(content_crc)),
        str(int(store_size)),
    )


def our_decode_frame(frame: bytes, capacity: int) -> bytes | None:
    result = common.run_harness(HARNESS, "decode-frame", frame, str(capacity))
    return result.stdout if result.returncode == 0 else None


def our_decode_frame_all(frames: bytes, capacity: int) -> bytes | None:
    result = common.run_harness(HARNESS, "decode-frame-all", frames, str(capacity))
    return result.stdout if result.returncode == 0 else None


def c_seat(args: list[str], data: bytes) -> subprocess.CompletedProcess:
    return subprocess.run([str(C_SEAT), *args], input=data, capture_output=True, check=False)


def c_seat_ok(args: list[str], data: bytes) -> bytes:
    result = c_seat(args, data)
    if result.returncode != 0:
        raise SystemExit(f"lz4-c {' '.join(args)} failed: {result.stderr.decode().strip()}")
    return result.stdout


def c_block_hc(data: bytes, level: int) -> bytes:
    return c_seat_ok(["block-hc", str(level)], data)


def c_frame_encode(
    data: bytes,
    level: int,
    bsid: int,
    linked: bool,
    block_crc: bool,
    content_crc: bool,
    store_size: bool,
) -> bytes:
    return c_seat_ok(
        [
            "frame-encode",
            str(level),
            str(bsid),
            str(int(linked)),
            str(int(block_crc)),
            str(int(content_crc)),
            str(int(store_size)),
        ],
        data,
    )


def c_frame_decode(frame: bytes) -> bytes | None:
    result = c_seat(["frame-decode"], frame)
    return result.stdout if result.returncode == 0 else None


def foreign_frame_decode(tool: Path, frame: bytes, expected: bytes) -> bool:
    ok, _output, _stderr = run_pair(tool, "decode-frame", frame, expected)
    return ok


def foreign_frame_encode(tool: Path, data: bytes) -> bytes:
    ok, frame, stderr = run_pair(tool, "encode-frame", data, b"")
    if not ok:
        raise SystemExit(f"{tool.name} encode-frame failed: {stderr!r}")
    return frame


def cli_frame_encode(data: bytes, flags: list[str]) -> bytes:
    fd, path = tempfile.mkstemp()
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
        result = subprocess.run(["lz4", "-c", *flags, path], capture_output=True, check=False)
        if result.returncode != 0:
            raise SystemExit(f"lz4 -c {' '.join(flags)} failed: {result.stderr.decode().strip()}")
        return result.stdout
    finally:
        Path(path).unlink()


def cli_frame_decode(frame: bytes) -> bytes | None:
    result = subprocess.run(["lz4", "-d", "-c"], input=frame, capture_output=True, check=False)
    return result.stdout if result.returncode == 0 else None


def check_cli_version() -> None:
    result = subprocess.run(["lz4", "--version"], capture_output=True, check=False)
    text = result.stdout.decode()
    if "v1.10.0" not in text:
        raise SystemExit(f"lz4 oracle expects the pinned CLI v1.10.0, saw {text!r}")


def hc_parity_rows() -> None:
    """Levels 2-12 match liblz4 v1.10.0 LZ4_compress_HC byte for byte."""
    global rows
    sizes = (0, 1, 2, 13, 14, 64, 255, 1024, 4096, 16384, 65536)
    for size in sizes:
        shapes = (
            (f"hc text {size}", phrase_shape(size)),
            (
                f"hc random {size}",
                random.Random(0x4C34 ^ size).randbytes(size),
            ),
            (f"hc two-symbol {size}", two_symbol_shape(size, 0x2B1 ^ size)),
            (f"hc rle {size}", b"A" * size),
        )
        for label, data in shapes:
            for level in range(2, 13):
                ours = our_encode_level(data, level)
                theirs = c_block_hc(data, level)
                if ours != theirs:
                    raise SystemExit(
                        f"{label} level {level}: our block differs from liblz4 "
                        f"1.10.0 ({len(ours)} vs {len(theirs)} bytes)"
                    )
                rows += 1


def check_frame_parity(
    data: bytes, label: str, config: tuple[int, int, bool, bool, bool, bool]
) -> None:
    level, bsid, linked, block_crc, content_crc, store_size = config
    ours = our_encode_frame(data, level, bsid, linked, block_crc, content_crc, store_size)
    theirs = c_frame_encode(data, level, bsid, linked, block_crc, content_crc, store_size)
    if ours != theirs:
        raise SystemExit(
            f"{label} cfg={(level, bsid, linked, block_crc, content_crc, store_size)}: "
            f"our frame differs from liblz4 1.10.0 ({len(ours)} vs {len(theirs)})"
        )


def frame_parity_rows() -> None:
    """Independent one-shot frames match LZ4F_compressFrame (levels 2-12)."""
    global rows
    small_configs = (
        (4, False, False, True, True),
        (4, False, True, True, True),
        (4, False, False, False, False),
        (5, False, False, True, True),
        (7, False, False, True, False),
    )
    for size in (0, 11, 1234):
        data = phrase_shape(size)
        for cfg in small_configs:
            for level in range(2, 13):
                check_frame_parity(data, f"frame parity text {size}", (level, *cfg))
                rows += 1
    for size in (65536, 70000):
        data = phrase_shape(size)
        for cfg in (
            (4, False, False, True, True),
            (4, False, True, True, True),
        ):
            for level in (2, 3, 9, 12):
                check_frame_parity(data, f"frame parity text {size}", (level, *cfg))
                rows += 1
    # optimalBSID reduces a 4 MB request to 256 KB for 180 KB of input.
    data = phrase_shape(180000)
    for level in (2, 3, 9, 12):
        check_frame_parity(data, "frame parity optimalBSID", (level, 7, False, False, True, True))
        rows += 1


def frame_shapes() -> list[tuple[str, bytes]]:
    return [
        ("empty", b""),
        ("text 100", phrase_shape(100)),
        ("text 70000", phrase_shape(70000)),
        ("random 100", random.Random(0xF4A3).randbytes(100)),
        ("two-symbol 70000", two_symbol_shape(70000, 0x2B2)),
        ("rle 70000", b"Q" * 70000),
    ]


def interop_our_frame(
    label: str,
    data: bytes,
    config: tuple[int, int, bool, bool, bool, bool],
) -> bytes:
    """Encode one frame with our encoder and decode it through every seat."""
    global rows
    level, bsid, linked, block_crc, content_crc, store_size = config
    frame_bytes = our_encode_frame(data, level, bsid, linked, block_crc, content_crc, store_size)
    if our_decode_frame(frame_bytes, len(data)) != data:
        raise SystemExit(f"{label}: our one-shot decoder disagreed with our encoder")
    rows += 1
    if c_frame_decode(frame_bytes) != data:
        raise SystemExit(f"{label}: liblz4 1.10.0 could not decode our frame")
    rows += 1
    if py_frame_decode(frame_bytes) != data:
        raise SystemExit(f"{label}: python lz4 could not decode our frame")
    rows += 1
    if not foreign_frame_decode(GO, frame_bytes, data):
        raise SystemExit(f"{label}: pierrec/lz4 could not decode our frame")
    rows += 1
    if not foreign_frame_decode(FLEX, frame_bytes, data):
        raise SystemExit(f"{label}: lz4_flex could not decode our frame")
    rows += 1
    return frame_bytes


def py_frame_decode(frame_bytes: bytes) -> bytes | None:
    try:
        return c_frame.decompress(frame_bytes)
    except RuntimeError:
        return None


def frame_interop_rows() -> None:
    """Our frames decode through every reference, and theirs through ours."""
    global rows
    configs = (
        (1, 4, False, False, True, True),
        (9, 4, False, False, True, True),
        (3, 4, True, True, True, True),
        (1, 4, True, False, False, False),
        (1, 5, False, False, True, True),
        (1, 6, False, False, True, False),
        (1, 7, False, True, False, True),
        (12, 4, False, False, True, True),
    )
    our_frames: dict[str, bytes] = {}
    for name, data in frame_shapes():
        for cfg in configs:
            label = f"our frame {name} cfg={cfg}"
            frame_bytes = interop_our_frame(label, data, cfg)
            our_frames.setdefault(name, frame_bytes)

    # Reference frames decoded by our one-shot and streaming decoders.
    c_configs = (
        (1, 4, False, False, True, True),
        (3, 4, True, True, True, True),
        (9, 4, False, True, False, False),
    )
    for name, data in frame_shapes():
        for cfg in c_configs:
            level, bsid, linked, block_crc, content_crc, store_size = cfg
            frame_bytes = c_frame_encode(
                data, level, bsid, linked, block_crc, content_crc, store_size
            )
            if our_decode_frame(frame_bytes, len(data)) != data:
                raise SystemExit(f"our decoder rejected liblz4 frame {name} {cfg}")
            rows += 1
        if (
            our_decode_frame_all(c_frame_encode(data, 1, 4, False, False, True, True), len(data))
            != data
        ):
            raise SystemExit(f"our streaming decoder rejected liblz4 frame {name}")
        rows += 1
        for kwargs in (
            {},
            {
                "content_checksum": True,
                "block_checksum": True,
                "block_linked": False,
                "store_size": False,
                "block_size": c_frame.BLOCKSIZE_MAX1MB,
            },
        ):
            frame_bytes = c_frame.compress(data, **kwargs)
            if our_decode_frame(frame_bytes, len(data)) != data:
                raise SystemExit(f"our decoder rejected python lz4 frame {name}")
            rows += 1
        go_frame = foreign_frame_encode(GO, data)
        if our_decode_frame(go_frame, len(data)) != data:
            raise SystemExit(f"our decoder rejected pierrec/lz4 frame {name}")
        rows += 1
        rust_frame = foreign_frame_encode(FLEX, data)
        if our_decode_frame(rust_frame, len(data)) != data:
            raise SystemExit(f"our decoder rejected lz4_flex frame {name}")
        rows += 1

    # CLI-generated frames decoded by our harness, and our frames by the CLI.
    check_cli_version()
    cli_flag_sets = (
        [],
        ["--no-frame-crc"],
        ["--content-size"],
        ["-BX"],
        ["-9"],
        ["-2"],
        ["-B4", "-BD"],
        ["-B5"],
    )
    for name, data in frame_shapes():
        for flags in cli_flag_sets:
            frame_bytes = cli_frame_encode(data, flags)
            if our_decode_frame(frame_bytes, len(data)) != data:
                raise SystemExit(f"our decoder rejected CLI frame {name} {flags}")
            rows += 1
        if cli_frame_decode(our_frames[name]) != data:
            raise SystemExit(f"CLI could not decode our frame {name}")
        rows += 1


def frame_flow_rows() -> None:
    """Concatenation, skippable, trailing, and truncation policy rows."""
    global rows
    first = our_encode_frame(b"first frame", 1, 4, False, False, True, True)
    second = our_encode_frame(b"second frame body", 9, 4, False, False, True, True)
    combined = first + second
    if our_decode_frame_all(combined, 11 + 17) != b"first framesecond frame body":
        raise SystemExit("streaming decoder could not walk concatenated frames")
    rows += 1
    if our_decode_frame(combined, 11) != b"first frame":
        raise SystemExit("one-shot decoder did not stop after the first frame")
    rows += 1
    if not foreign_frame_decode(GO, combined, b"first framesecond frame body"):
        raise SystemExit("pierrec/lz4 could not walk concatenated frames")
    rows += 1

    skippable = b"\x50\x2a\x4d\x18\x03\x00\x00\x00xyz"
    skippable_frame = skippable + first
    if our_decode_frame(skippable_frame, 11) != b"first frame":
        raise SystemExit("one-shot decoder did not skip a leading skippable frame")
    rows += 1
    if our_decode_frame_all(skippable_frame, 11) != b"first frame":
        raise SystemExit("streaming decoder did not skip a leading skippable frame")
    rows += 1
    if c_frame_decode(skippable_frame) != b"first frame":
        raise SystemExit("liblz4 could not decode our skippable-leading frame")
    rows += 1

    if our_decode_frame(skippable, 0) != b"":
        raise SystemExit("one-shot decoder did not accept a skippable-only flow")
    rows += 1
    if our_decode_frame_all(skippable, 0) != b"":
        raise SystemExit("streaming decoder did not accept a skippable-only flow")
    rows += 1
    if c_frame_decode(skippable) != b"":
        raise SystemExit("liblz4 did not accept a skippable-only flow")
    rows += 1

    truncated_skippable = b"\x50\x2a\x4d\x18\x0a\x00\x00\x00123"
    if our_decode_frame(truncated_skippable, 0) is not None:
        raise SystemExit("our decoder accepted a truncated skippable frame")
    rows += 1
    if c_frame_decode(truncated_skippable) is not None:
        raise SystemExit("liblz4 accepted a truncated skippable frame")
    rows += 1

    trailing = first + b"\x00\x00\x00\x00"
    if our_decode_frame(trailing, 11) != b"first frame":
        raise SystemExit("one-shot decoder did not ignore trailing bytes")
    rows += 1
    if our_decode_frame_all(trailing, 11) is not None:
        raise SystemExit("streaming decoder accepted trailing garbage")
    rows += 1
    if c_frame_decode(trailing) is not None:
        raise SystemExit("liblz4 accepted trailing garbage")
    rows += 1


def corrupt_frame_cases() -> list[tuple[str, bytes, int]]:
    """Corrupt or truncated frames and the target capacity to try."""
    cases: list[tuple[str, bytes, int]] = [
        ("empty input", b"", 0),
        ("wrong magic", b"\x00\x22\x4d\x18\x60\x40\x82\x00\x00\x00\x00", 0),
        ("bad version", b"\x04\x22\x4d\x18\x20\x40\x82\x00\x00\x00\x00", 0),
        (
            "reserved FLG bit",
            b"\x04\x22\x4d\x18\x62\x40\x82\x00\x00\x00\x00",
            0,
        ),
        (
            "reserved BD high",
            b"\x04\x22\x4d\x18\x60\xc0\x82\x00\x00\x00\x00",
            0,
        ),
        (
            "reserved BD low",
            b"\x04\x22\x4d\x18\x60\x41\x82\x00\x00\x00\x00",
            0,
        ),
        (
            "bad block size id",
            b"\x04\x22\x4d\x18\x60\x00\x64\x00\x00\x00\x00",
            0,
        ),
        (
            "bad header checksum",
            b"\x04\x22\x4d\x18\x60\x40\x83\x00\x00\x00\x00",
            0,
        ),
        ("legacy magic", b"\x02\x21\x4c\x18", 0),
        (
            "block size over max compressed",
            b"\x04\x22\x4d\x18\x60\x40\x82\x01\x00\x01\x00",
            0,
        ),
        (
            "block size over max uncompressed",
            b"\x04\x22\x4d\x18\x60\x40\x82\x01\x00\x01\x80",
            0,
        ),
    ]
    checksum_frame = our_encode_frame(
        b"the quick brown fox jumps over the lazy dog",
        1,
        4,
        False,
        False,
        True,
        True,
    )
    cases.append(
        ("bad content checksum", checksum_frame[:-1] + bytes([checksum_frame[-1] ^ 1]), 43)
    )
    # Content size mismatch: the default frame carries a content size field
    # at bytes 6..13 and the HC at byte 14.
    wrong_size = bytearray(checksum_frame)
    wrong_size[6] ^= 1
    wrong_size[14] = frame_header_checksum(bytes(wrong_size[4:14]))
    cases.append(("content size mismatch", bytes(wrong_size), 43))
    block_crc_frame = our_encode_frame(b"hello world", 1, 4, False, True, False, False)
    bad_block_crc = bytearray(block_crc_frame)
    bad_block_crc[22] ^= 1
    cases.append(("bad block checksum", bytes(bad_block_crc), 11))
    for prefix in (0, 1, 3, 4, 5, 6, 7, 10):
        cases.append(
            (
                f"truncated empty frame prefix {prefix}",
                b"\x04\x22\x4d\x18\x60\x40\x82\x00\x00\x00\x00"[:prefix],
                0,
            )
        )
    return cases


def frame_header_checksum(descriptor: bytes) -> int:
    """XXH32 of the descriptor, second byte, for the corrupt-size case."""
    p1, p2, p3, p4, p5 = 0x9E3779B1, 0x85EBCA77, 0xC2B2AE3D, 0x27D4EB2F, 0x165667B1
    mask = 0xFFFFFFFF

    def rotl(value: int, shift: int) -> int:
        return ((value << shift) | (value >> (32 - shift))) & mask

    acc = (p5 + len(descriptor)) & mask
    at = 0
    while at + 4 <= len(descriptor):
        lane = int.from_bytes(descriptor[at : at + 4], "little")
        acc = (rotl((acc + lane * p3) & mask, 17) * p4) & mask
        at += 4
    while at < len(descriptor):
        acc = (rotl((acc + descriptor[at] * p5) & mask, 11) * p1) & mask
        at += 1
    acc ^= acc >> 15
    acc = (acc * p2) & mask
    acc ^= acc >> 13
    acc = (acc * p3) & mask
    acc ^= acc >> 16
    return (acc >> 8) & 0xFF


def frame_corrupt_rows() -> None:
    """Each corrupt frame is refused by our decoder, liblz4, and Python."""
    global rows
    for label, data, capacity in corrupt_frame_cases():
        if our_decode_frame(data, capacity) is not None:
            raise SystemExit(f"{label}: our decoder accepted a corrupt frame")
        rows += 1
        if c_frame_decode(data) is not None:
            raise SystemExit(f"{label}: liblz4 accepted a corrupt frame")
        rows += 1
        if py_frame_decode(data) is not None:
            raise SystemExit(f"{label}: python lz4 accepted a corrupt frame")
        rows += 1


def flex_version() -> str:
    """The pinned `lz4_flex` version, read from the lockfile the build uses."""
    lock = tomllib.loads(FLEX_LOCK.read_text())
    for package in lock["package"]:
        if package["name"] == "lz4_flex":
            return package["version"]
    raise SystemExit(f"{FLEX_LOCK} does not pin lz4_flex")


def main() -> int:
    for label, data in corpus():
        check_round_trip(label, data)

    # The late-match class: short two-symbol inputs over many seeds, so the
    # 12-byte margin is exercised across the scan's phase rather than at one
    # size. A single 13-byte vector stopped reaching the scan when the
    # literal-only minimum rose to 14, and nothing noticed.
    for length in range(14, 65):
        for seed in range(8):
            rng = random.Random((length << 8) ^ seed ^ 0x5EED)
            data = bytes(97 + rng.getrandbits(1) for _ in range(length))
            check_round_trip(f"two-symbol {length}/{seed}", data)

    # Structurally valid blocks whose tails break the encoder-side 5-byte and
    # 12-byte restrictions. The final token's low nibble is unused.
    expect_valid("empty", b"\x00", b"")
    expect_valid("final token low bits", b"\x0f", b"")
    expect_valid("late match", b"\x40abcd\x04\x00\x00", b"abcdabcd")
    expect_valid("one trailing literal", b"\x40abcd\x04\x00\x10z", b"abcdabcdz")
    expect_valid("zero-literal match", b"\x40abcd\x04\x00\x00\x04\x00\x00", b"abcd" * 3)
    expect_valid("literal 15", b"\xf0\x00123456789abcdef", b"123456789abcdef")
    expect_valid("match 19", b"\x1fA\x01\x00\x00\x00", b"A" * 20)
    expect_valid("match extension", b"\x1fA\x01\x00\xff\x00\x00", b"A" * 275)

    invalid = (
        ("empty source", b"", 0),
        ("missing literal extension", b"\xf0", 0),
        ("truncated literal extension", b"\xf0\xff", 0),
        ("truncated literals", b"\x30ab", 3),
        ("literal overflow", b"\x30abc", 2),
        ("missing offset", b"\x10A", 5),
        ("truncated offset", b"\x10A\x01", 5),
        ("zero offset", b"\x10A\x00\x00\x00", 5),
        ("offset before output", b"\x10A\x02\x00\x00", 5),
        ("missing match extension", b"\x1fA\x01\x00", 20),
        ("truncated match extension", b"\x1fA\x01\x00\xff", 275),
        ("missing final literals", b"\x10A\x01\x00", 5),
        ("match overflow", b"\x11A\x01\x00\x00", 5),
        ("output underflow", b"\x10A\x01\x00\x00", 6),
        ("trailing token", b"\x30abc\x00", 3),
    )
    for label, block, decoded_len in invalid:
        expect_invalid(label, block, decoded_len)

    # Every strict prefix of a foreign block is truncated against the known
    # decoded length. This catches a decoder that accepts a complete-looking
    # final literal sequence before the real block's end.
    data = b"abc123" * 100
    foreign = go_encode(data)
    for cut in range(len(foreign)):
        expect_invalid(f"foreign prefix {cut}", foreign[:cut], len(data))

    mutation_sweep()

    hc_parity_rows()
    frame_parity_rows()
    frame_interop_rows()
    frame_flow_rows()
    frame_corrupt_rows()

    assert rows == EXPECTED_ROWS, f"lz4-oracle: {rows} rows, expected {EXPECTED_ROWS}"
    print(
        f"lz4-oracle: {rows} rows against pierrec/lz4 v4.1.34, liblz4 1.10.0, "
        f"python lz4 4.4.5, and lz4_flex {flex_version()}: blocks, HC levels 2-12, "
        "frames in both directions, the CLI frame matrix, concatenation, "
        "skippable frames, corruption, and the block mutation sweep: OK"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
