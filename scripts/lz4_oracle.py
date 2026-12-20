"""Check raw LZ4 blocks against pierrec/lz4, liblz4, and lz4_flex.

All three references run in both directions over empty and tiny inputs,
compressible, random, and two-symbol data, and the 13-byte, 16-KiB, and 64-KiB
boundaries. Foreign Go, C, and Rust blocks decode through this package. This
package's blocks decode through Go, liblz4's exact-capacity decoder, and
`lz4_flex::block`. Then the mutation sweep runs both decoders over the same
edited blocks and compares their verdicts line by line. Hand-composed rows pin
valid tails that break encoder-side restrictions and the corrupt-input
refusals, and lz4_flex answers those rows too.

`lz4_flex` is the consumer's interop target. Its seat holds every block to this
repository's contract: the decoded bytes must be exactly `decoded_len`, so a
short decode counts as a refusal. Otherwise `decompress_into`'s max-buffer
semantics would look like an acceptance where this decoder refuses.

Run with `just lz4-oracle`. The harnesses are `zig-out/bin/lz4-oracle`,
`zig-out/bin/lz4-go`, and `zig-out/bin/lz4-flex`; the shared plumbing is in
`scripts/oracle_common.py`. The `lz4_flex` pin is `scripts/lz4_flex/Cargo.lock`,
which the recipe builds with `cargo build --locked`.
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

ROOT = common.ROOT
HARNESS = ROOT / "zig-out/bin/lz4-oracle"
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
EXPECTED_ROWS = 8980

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

    assert rows == EXPECTED_ROWS, f"lz4-oracle: {rows} rows, expected {EXPECTED_ROWS}"
    print(
        f"lz4-oracle: {rows} rows against pierrec/lz4 v4.1.34, liblz4, and "
        f"lz4_flex {flex_version()}, both directions, {len(SIZES)} sizes in three "
        f"forms, {MUTATIONS_PER_BASE} mutations per corpus block in a verdict sweep, "
        "valid foreign tails, corruption, and every strict prefix of a foreign "
        "block: OK"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
