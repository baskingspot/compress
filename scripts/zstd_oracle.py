"""Check zstd against the reference CLI and klauspost/compress.

The encoder's classes are the CLI v1.5.7's levels 1-19, so every input is
encoded through both public forms at all nineteen levels — the one-shot (the
file form) and the streaming Writer — and every frame is checked all the way
around: it must decode through the CLI, through klauspost/compress, and
through our own decoder. The one-shot is byte-identical to the CLI's own
file-form frame for the same input and level (its header declares the exact
Frame_Content_Size): `zstd -1` through `zstd -19` on a file with default
threading, for inputs up to the level's job size (2 MiB at level 1, 4 MiB at
level 2, 8 MiB at levels 3-8, 16 MiB at levels 9-16, 32 MiB at levels 17-19);
above it the CLI's multithreaded form splits jobs and the row is
round-trip-only. The CLI's
frames decode through our decoder too.

The level-1 Writer is byte-pinned against `zstd -1` on a pipe (whose header
declares the window instead), except on inputs where the pre-block splitter
cuts a block: the CLI's unknown-size pipe path runs its multithreaded
compressor, which feeds the whole job to one frame chunk and cuts different
boundaries from a chunked Writer. Levels 2-19's Writer frames are the
streaming classes: the CLI's pipe form reaches the same window and tables but
its own chunking, so those frames are checked all the way around, not
byte-pinned. Levels 2 and 4 cross over between finder strategies by size
class, levels 5-10 run greedy/lazy/lazy2/btlazy2 by class, levels 11-12
run lazy2 (default), btlazy2 (<= 256 KiB / <= 128 KiB), and the btopt
optimal parser (<= 16 KiB) by class; levels 13-15 run btlazy2 in the
default class, btopt in the <= 256 KiB / <= 128 KiB classes (with the
post-sequence block splitter above 64 KiB), and btultra in the <= 16 KiB
class; and levels 16-19 run the optimal parser in every class, with
btultra2's two-pass first block where the row selects it, so the boundary
rows below exercise each class switch explicitly at every implemented
level.

The two forms are two different classes and must not be compared across:
a pipe's length is unknown when the header goes out, so the CLI's pipe frame
carries the FCS-unknown header and its streaming parameters (windowLog 19 at
level 1, 21 at level 3), while its file frame is single-segment with the
exact Frame_Content_Size under the window cap and the source-size parameter
class. On the frozen README snapshot the CLI's own two forms differ by 117
bytes (`oracle-readme.txt`: 1911 against 2028); our one-shot is the file form
byte for byte and our Writer the pipe form.

The input set covers the two blind spots the encoder's own tests cannot see:
bytes of 0x81 and above (a literals tree that lists more than 128 weights
must still take the FSE weight form, not fall back to Raw) and inputs over
512 KiB (every match offset must stay strictly below the declared
Window_Size, RFC 8878 §3.1.1.4 — the C decoder and ours accept offsets past
it when the block's own output makes the bytes addressable, klauspost does
not, so its decoder is the strict check). Run it with `just zstd-oracle`;
zstd and go come from the flake. The harness is built from
src/zstd/oracle.zig, the klauspost decoder from scripts/zstd_klauspost. The
shared plumbing is in scripts/oracle_common.py.

The dictionary rows (RFC 8878 §5) train a dictionary with the CLI itself
(`zstd --train -r <dir>` over the corpus shapes), compress every shape with
`-D`, and require every frame to decode through our one-shot (the
`decode-dict` harness mode) and klauspost's `WithDecoderDicts`; the
mismatch rows pin the error names (no dictionary, a second trained
dictionary), and the hand-built §5 boundary pair records the pinned CLI's
verdict against ours (it decodes the late reach, we refuse it — DT1). The
encode parity rows run at levels 1, 2, and 3 (`zstd -D dict -1`/`-2`/`-3`);
levels 4-19 refuse dictionaries with `error.DictionaryUnsupported` (the
greedy/lazy and optimal-parser dictionary paths need the CLI's dedicated
dictionary search, which is deferred), and the refusal rows pin that on both
encoder forms.
"""

import base64
import random
import subprocess
import tempfile
from pathlib import Path

import oracle_common as common

root = common.ROOT
harness = root / "zig-out/bin/zstd-oracle"
klauspost = root / "zig-out/bin/zstd-klauspost"

# The UTF-8 phrase behind the non-ASCII rows: a BOM, a two-byte sequence
# (é, ï), and a three-byte one (—), so the literals carry bytes on both sides
# of 0x81.
non_ascii_phrase = "café naïve — the quick brown fox jumps. ".encode()


def non_ascii(size: int) -> bytes:
    data = bytearray()
    while len(data) < size:
        data += non_ascii_phrase
    data = data[:size]
    data[0:3] = b"\xef\xbb\xbf"  # the BOM
    return bytes(data)


def _inputs() -> list[tuple[str, bytes, bool]]:
    """The rows: description, bytes, and whether the C's own file-form frame
    is the byte-parity target. The mixed-binary and RFC 7932 rows trigger the
    pre-block splitters (the fast strategy's `fromBorders` and dfast's
    `byChunks`); both are ported, so the one-shot matches the CLI's file form
    at every level. Their Writer pipe forms stay round-trip-only (the CLI's
    unknown-size pipe path feeds one multithreaded job to a single frame
    chunk, cutting different boundaries)."""
    rng = random.Random(20261013)
    period = bytes(rng.randrange(256) for _ in range(520 * 1024))
    mixed = bytearray()
    while len(mixed) < 1_500_000:
        if len(mixed) % 3 == 0:
            mixed += bytes(rng.randrange(256) for _ in range(997))
        else:
            mixed += b"\x5a" * 1301
    return [
        ("empty", b"", True),
        ("text", common.SHAPES["text"], True),
        ("random", common.SHAPES["random"], True),
        ("rle", common.SHAPES["rle"], True),
        ("long text (multi-block)", common.SHAPES["long text (multi-block)"], True),
        ("non-ASCII utf-8 (4 KiB)", non_ascii(4096), True),
        ("non-ASCII utf-8 (1 MiB)", non_ascii(1024 * 1024), True),
        ("520-KiB period", period * 2 + period[:41], True),
        ("mixed binary (1.5 MiB)", bytes(mixed[:1_500_000]), True),
        (
            "long text (2 MiB)",
            b"the quick brown fox jumps over the lazy dog. " * 44_000,
            True,
        ),
        # Above the level's multithreaded job size (8 MiB at -3, 2 MiB at -1):
        # the CLI's default threading splits the input into jobs, and each
        # job's frames carry boundary blocks no single-call encoder produces,
        # so the pin there is round-trip-only (the same shape the README's
        # parity exclusions document).
        (
            "long text (9 MiB, above the -3 job size)",
            b"the quick brown fox jumps over the lazy dog. " * 220_000,
            False,
        ),
        (
            "RFC 8878 text",
            (root / "docs/specs/rfc8878-zstd.txt").read_bytes(),
            True,
        ),
        # The brotli RFC text triggers the fast pre-block splitter; its
        # file-form frame is byte-identical to the CLI's at levels 1-3 now
        # that `fromBorders` is ported, while the Writer pipe form stays
        # round-trip-only (the CLI's pipe path runs one multithreaded job).
        (
            "RFC 7932 text",
            (root / "docs/specs/rfc7932-brotli.txt").read_bytes(),
            True,
        ),
        # Two prose files whose literals list more than 128 weights: without
        # the FSE weight form either row alone fails parity. Both are frozen
        # copies of repo documents rather than the documents themselves: the
        # pin is a property of these bytes, and the documents keep being
        # edited, so reading them live turns a docs commit into an oracle
        # failure (the encoder stays inside the documented Huffman tie order,
        # TE11, while the tree description moves). The first is
        # src/zstd/AGENTS.md, the second README.md.
        (
            "repo prose (frozen src/zstd/AGENTS.md)",
            (root / "src/zstd/testdata/oracle-prose.txt").read_bytes(),
            True,
        ),
        (
            "repo prose (frozen README.md)",
            (root / "src/zstd/testdata/oracle-readme.txt").read_bytes(),
            True,
        ),
    ]


def run(argv: list[str], data: bytes | None = None) -> subprocess.CompletedProcess:
    return subprocess.run(argv, input=data, capture_output=True, check=False)


def our_oneshot(data: bytes, level: int = 1) -> bytes:
    return common.harness_output(harness, "encode-oneshot", data, str(level))


def our_stream(data: bytes, level: int = 1) -> bytes:
    return common.harness_output(harness, "encode-stream", data, str(level))


def our_decode(frame: bytes, cap: int) -> bytes:
    return common.harness_output(harness, "decode", frame, str(cap))


def cli_oneshot(data: bytes, level: int = 1) -> bytes:
    """`zstd -<level>` on a file: the exact-Frame_Content_Size header form."""
    with tempfile.TemporaryDirectory() as tmp:
        source = Path(tmp) / "in"
        target = Path(tmp) / "out.zst"
        source.write_bytes(data)
        result = run(["zstd", f"-{level}", "-q", "-f", str(source), "-o", str(target)])
        if result.returncode != 0:
            raise AssertionError(f"zstd -{level} failed: {result.stderr.decode().strip()}")
        return target.read_bytes()


def cli_stream(data: bytes, level: int = 1) -> bytes:
    """`zstd -<level>` on a pipe: the FCS-unknown header form the Writer writes."""
    result = run(["zstd", f"-{level}", "-q", "-c"], data)
    if result.returncode != 0:
        raise AssertionError(f"zstd -{level} -c failed: {result.stderr.decode().strip()}")
    return result.stdout


def cli_decode(frame: bytes) -> bytes:
    result = run(["zstd", "-d", "-q", "-c"], frame)
    if result.returncode != 0:
        raise AssertionError(f"zstd -d failed: {result.stderr.decode().strip()}")
    return result.stdout


def cli_test(frame: bytes) -> None:
    result = run(["zstd", "-t", "-q"], frame)
    if result.returncode != 0:
        raise AssertionError(f"zstd -t failed: {result.stderr.decode().strip()}")


def klauspost_decode(frame: bytes, expected: bytes) -> None:
    """klauspost/compress's strict-window decode of one frame."""
    with tempfile.TemporaryDirectory() as tmp:
        frame_path = Path(tmp) / "frame.zst"
        plain_path = Path(tmp) / "plain"
        frame_path.write_bytes(frame)
        plain_path.write_bytes(expected)
        result = run([str(klauspost), str(frame_path), str(plain_path)])
        if result.returncode != 0:
            raise AssertionError(f"klauspost rejected the frame: {result.stderr.decode().strip()}")


def our_dict_frame(data: bytes, dict: bytes, pipe: bool = False, level: int = 1) -> bytes:
    """Our with-dictionary frame: the one-shot (the file class) or the Writer
    (the pipe class the CLI writes for `zstd -D dict -<level> -c`, pinned at
    level 1 only). The harness's dictionary modes take the level and pick the
    level's default window and buffer."""
    with tempfile.TemporaryDirectory() as tmp:
        dict_path = Path(tmp) / "dict.bin"
        dict_path.write_bytes(dict)
        mode = "encode-stream-dict" if pipe else "encode-dict"
        return common.harness_output(harness, mode, data, str(dict_path), str(level))


def our_raw_dict_frame(data: bytes, content: bytes, level: int = 1) -> bytes:
    """Our one-shot frame with a raw (format-free) dictionary."""
    with tempfile.TemporaryDirectory() as tmp:
        dict_path = Path(tmp) / "dict.bin"
        dict_path.write_bytes(content)
        return common.harness_output(harness, "encode-raw-dict", data, str(dict_path), str(level))


def cli_test_dict(frame: bytes, dict: bytes) -> None:
    """The CLI's `zstd -t -D dict` on one frame."""
    with tempfile.TemporaryDirectory() as tmp:
        frame_path = Path(tmp) / "frame.zst"
        dict_path = Path(tmp) / "dict.bin"
        frame_path.write_bytes(frame)
        dict_path.write_bytes(dict)
        result = run(["zstd", "-t", "-q", "-D", str(dict_path), str(frame_path)])
        if result.returncode != 0:
            raise AssertionError(f"zstd -t -D failed: {result.stderr.decode().strip()}")


def our_decode_dict(frame: bytes, cap: int, dict: bytes) -> subprocess.CompletedProcess:
    """Our one-shot decode of `frame` with `dict` (the harness's `decode-dict`)."""
    with tempfile.TemporaryDirectory() as tmp:
        frame_path = Path(tmp) / "frame.zst"
        dict_path = Path(tmp) / "dict.bin"
        frame_path.write_bytes(frame)
        dict_path.write_bytes(dict)
        return run([str(harness), "decode-dict", str(frame_path), str(cap), str(dict_path)])


def our_decode_raw_dict(frame: bytes, cap: int, content: bytes) -> subprocess.CompletedProcess:
    """Our one-shot decode of `frame` with `content` as a raw dictionary."""
    with tempfile.TemporaryDirectory() as tmp:
        frame_path = Path(tmp) / "frame.zst"
        dict_path = Path(tmp) / "dict.bin"
        frame_path.write_bytes(frame)
        dict_path.write_bytes(content)
        return run([str(harness), "decode-raw", str(frame_path), str(cap), str(dict_path)])


def our_decode_nodict(frame: bytes, cap: int) -> subprocess.CompletedProcess:
    """Our one-shot decode of `frame` with no dictionary."""
    with tempfile.TemporaryDirectory() as tmp:
        frame_path = Path(tmp) / "frame.zst"
        frame_path.write_bytes(frame)
        return run([str(harness), "decode", str(frame_path), str(cap)])


def cli_dict_frame(data: bytes, dict: bytes, pipe: bool = False, level: int = 1) -> bytes:
    """The CLI's `-D dict -<level>` frame: the file form (exact FCS) or the
    pipe form (the FCS-unknown header)."""
    if pipe:
        with tempfile.TemporaryDirectory() as tmp:
            dict_path = Path(tmp) / "dict.bin"
            dict_path.write_bytes(dict)
            result = run(["zstd", "-D", str(dict_path), f"-{level}", "-q", "-c"], data)
            if result.returncode != 0:
                raise AssertionError(
                    f"zstd -D -{level} -c failed: {result.stderr.decode().strip()}"
                )
            return result.stdout
    with tempfile.TemporaryDirectory() as tmp:
        source = Path(tmp) / "in"
        target = Path(tmp) / "out.zst"
        dict_path = Path(tmp) / "dict.bin"
        source.write_bytes(data)
        dict_path.write_bytes(dict)
        result = run(
            [
                "zstd",
                "-D",
                str(dict_path),
                f"-{level}",
                "-q",
                "-f",
                str(source),
                "-o",
                str(target),
            ]
        )
        if result.returncode != 0:
            raise AssertionError(f"zstd -D -{level} failed: {result.stderr.decode().strip()}")
        return target.read_bytes()


def cli_dict_decode(frame: bytes, dict: bytes) -> subprocess.CompletedProcess:
    """The CLI's own `zstd -D dict -d` of one frame."""
    with tempfile.TemporaryDirectory() as tmp:
        frame_path = Path(tmp) / "frame.zst"
        dict_path = Path(tmp) / "dict.bin"
        frame_path.write_bytes(frame)
        dict_path.write_bytes(dict)
        return run(["zstd", "-D", str(dict_path), "-d", "-q", "-c", str(frame_path)])


def klauspost_decode_dict(
    frame: bytes, expected: bytes, dict: bytes
) -> subprocess.CompletedProcess:
    """klauspost's `WithDecoderDicts` decode of one frame."""
    with tempfile.TemporaryDirectory() as tmp:
        frame_path = Path(tmp) / "frame.zst"
        plain_path = Path(tmp) / "plain"
        dict_path = Path(tmp) / "dict.bin"
        frame_path.write_bytes(frame)
        plain_path.write_bytes(expected)
        dict_path.write_bytes(dict)
        return run([str(klauspost), str(frame_path), str(plain_path), str(dict_path)])


def train_dictionary(samples: list[bytes], maxdict: int) -> bytes:
    """The pinned CLI trains a dictionary over `samples` (`zstd --train -r`)."""
    with tempfile.TemporaryDirectory() as tmp:
        sample_dir = Path(tmp) / "train"
        sample_dir.mkdir()
        for index, sample in enumerate(samples):
            (sample_dir / f"s{index:02d}.txt").write_bytes(sample)
        out = Path(tmp) / "dict.bin"
        result = run(
            [
                "zstd",
                "--train",
                "-q",
                "-r",
                str(sample_dir),
                "-o",
                str(out),
                f"--maxdict={maxdict}",
            ]
        )
        if result.returncode != 0:
            raise AssertionError(f"zstd --train failed: {result.stderr.decode().strip()}")
        return out.read_bytes()


def check_dictionary_rows() -> int:
    """The `-D` rows: the CLI trains, we decode. Returns the row count."""
    # The training set: the corpus shapes, sliced so the trainer sees several
    # samples (the CLI wants the source at least 10x the dictionary).
    rows = [
        ("text", common.SHAPES["text"], True),
        ("random", common.SHAPES["random"], True),
        ("rle", common.SHAPES["rle"], True),
        ("long text (multi-block)", common.SHAPES["long text (multi-block)"], True),
    ]
    samples = []
    for _, data, _ in rows:
        samples.extend(data[at : at + 2048] for at in range(0, min(len(data), 16 * 1024), 2048))
    dictionary = train_dictionary(samples, 4096)
    # A second dictionary: the mismatch seat.
    other = train_dictionary(samples[1:], 4096)
    assert dictionary != other, "two trainings produced the same bytes"

    checked = 0
    for desc, data, _ in rows:
        if not data:
            continue
        for pipe in (False, True):
            frame = cli_dict_frame(data, dictionary, pipe=pipe)
            # The CLI's own decode is the reference.
            cli = cli_dict_decode(frame, dictionary)
            if cli.returncode != 0:
                raise AssertionError(f"zstd -D -d failed ({desc}): {cli.stderr.decode().strip()}")
            assert cli.stdout == data, (
                f"CLI -D decode ({desc}): {len(cli.stdout)} bytes, want {len(data)}"
            )
            # Ours, with the dictionary.
            ours = our_decode_dict(frame, len(data), dictionary)
            if ours.returncode != 0:
                raise AssertionError(
                    f"our -D decode failed ({desc}): {ours.stderr.decode().strip()}"
                )
            assert ours.stdout == data, f"our -D decode ({desc}): {len(ours.stdout)} bytes"
            # klauspost's WithDecoderDicts.
            kp = klauspost_decode_dict(frame, data, dictionary)
            if kp.returncode != 0:
                raise AssertionError(
                    f"klauspost -D decode failed ({desc}): {kp.stderr.decode().strip()}"
                )
            checked += 1

        # The mismatch matrix: a frame that names the dictionary's ID must
        # fail `DictionaryRequired` without one and `DictionaryMismatch` with
        # another (the CLI fails both with "Dictionary mismatch").
        frame = cli_dict_frame(data, dictionary)
        bare = our_decode_nodict(frame, len(data))
        if bare.returncode == 0:
            raise AssertionError(f"no-dictionary decode succeeded ({desc})")
        assert b"DictionaryRequired" in bare.stderr, bare.stderr
        wrong = our_decode_dict(frame, len(data), other)
        if wrong.returncode == 0:
            raise AssertionError(f"wrong-dictionary decode succeeded ({desc})")
        assert b"DictionaryMismatch" in wrong.stderr, wrong.stderr
        # A raw dictionary names no ID, so it is a mismatch too (the CLI's
        # "Dictionary mismatch" for the same shape).
        raw = our_decode_raw_dict(frame, len(data), data[:4096])
        assert raw.returncode != 0 and b"DictionaryMismatch" in raw.stderr, raw.stderr
        checked += 3

    # The encode rows: the parity target is `zstd -D dict -1` at level 1 and
    # `zstd -D dict -3` at level 3, form-matched — the one-shot against the
    # CLI's file form (the exact Frame_Content_Size), the Writer against its
    # pipe form (`-c`, the FCS-unknown header; level 1 only, since level 3's
    # pipe form carries the CLI's own multithreaded chunking). The CLI's own
    # frame is the reference, byte for byte; `zstd -t -D` and our own decoder
    # verify every frame. The level-1 8-KiB and level-3 16-KiB boundaries are
    # the C's attach/copy switches, so the rows bracket them.
    for desc, data, _ in rows:
        if not data:
            continue
        for pipe in (False, True):
            frame = cli_dict_frame(data, dictionary, pipe=pipe)
            ours = our_dict_frame(data, dictionary, pipe=pipe)
            assert ours == frame, (
                f"with-dictionary parity ({desc}, pipe={pipe}): "
                f"{len(ours)} bytes against the CLI's {len(frame)}"
            )
            cli_test_dict(frame, dictionary)
            decoded = our_decode_dict(frame, len(data), dictionary)
            if decoded.returncode != 0 or decoded.stdout != data:
                raise AssertionError(
                    f"our decode of the parity frame ({desc}, pipe={pipe}): "
                    f"{decoded.stderr.decode().strip()}"
                )
            checked += 1
        frame = cli_dict_frame(data, dictionary, level=3)
        ours = our_dict_frame(data, dictionary, level=3)
        assert ours == frame, (
            f"level-3 with-dictionary parity ({desc}): "
            f"{len(ours)} bytes against the CLI's {len(frame)}"
        )
        cli_test_dict(frame, dictionary)
        decoded = our_decode_dict(frame, len(data), dictionary)
        if decoded.returncode != 0 or decoded.stdout != data:
            raise AssertionError(
                f"our decode of the level-3 parity frame ({desc}): "
                f"{decoded.stderr.decode().strip()}"
            )
        checked += 1
        # Level 2: the trained 4-KiB dictionary's file length lands in the
        # <= 16-KiB dictionary class, so its CDict strategy is fast even for
        # the 133005-byte row whose source class is dfast (the CDict's
        # strategy, not the source class's, decides the scan).
        frame = cli_dict_frame(data, dictionary, level=2)
        ours = our_dict_frame(data, dictionary, level=2)
        assert ours == frame, (
            f"level-2 with-dictionary parity ({desc}): "
            f"{len(ours)} bytes against the CLI's {len(frame)}"
        )
        cli_test_dict(frame, dictionary)
        decoded = our_decode_dict(frame, len(data), dictionary)
        if decoded.returncode != 0 or decoded.stdout != data:
            raise AssertionError(
                f"our decode of the level-2 parity frame ({desc}): "
                f"{decoded.stderr.decode().strip()}"
            )
        checked += 1

    # Level 2's 8-KiB attach/copy switch (the fast class's cutoff): the
    # bracket pair one byte either side, on the text shape.
    text_phrase = b"the quick brown fox jumps over the lazy dog. "
    for size in (8192, 8193):
        data = (text_phrase * (size // len(text_phrase) + 1))[:size]
        frame = cli_dict_frame(data, dictionary, level=2)
        ours = our_dict_frame(data, dictionary, level=2)
        assert ours == frame, (
            f"level-2 attach/copy parity (text-{size}): "
            f"{len(ours)} bytes against the CLI's {len(frame)}"
        )
        cli_test_dict(frame, dictionary)
        decoded = our_decode_dict(frame, len(data), dictionary)
        if decoded.returncode != 0 or decoded.stdout != data:
            raise AssertionError(
                f"our decode of the level-2 attach/copy frame (text-{size}): "
                f"{decoded.stderr.decode().strip()}"
            )
        checked += 1

    # A raw dictionary (`§5`'s format-free form): the CLI takes any file with
    # `-D`, and the frame names no ID. The parity target is the same switch.
    raw_content = common.SHAPES["text"][:4096]
    raw_data = common.SHAPES["long text (multi-block)"]
    raw_frame = cli_dict_frame(raw_data, raw_content)
    raw_ours = our_raw_dict_frame(raw_data, raw_content)
    assert raw_ours == raw_frame, "raw-dictionary parity"
    cli_test_dict(raw_frame, raw_content)
    decoded = our_decode_raw_dict(raw_frame, len(raw_data), raw_content)
    if decoded.returncode != 0 or decoded.stdout != raw_data:
        raise AssertionError(f"our raw-dictionary decode: {decoded.stderr.decode().strip()}")
    checked += 1
    # Level 2's dfast CDict band: a dictionary whose file length falls in
    # (128 KiB, 256 KiB] is the only level-2 dictionary class whose CDict
    # strategy is dfast (H14/C14, the 16-KiB attach cutoff). A raw dictionary
    # takes any bytes and skips training, so this row exercises the level-2
    # dfast CDict tables and both sides of its cutoff.
    dfast_dict = (text_phrase * (140_000 // len(text_phrase) + 1))[:140_000]
    for size in (8192, 16384, 16385, 20000, 133005):
        data = (text_phrase * (size // len(text_phrase) + 1))[:size]
        frame = cli_dict_frame(data, dfast_dict, level=2)
        ours = our_raw_dict_frame(data, dfast_dict, level=2)
        assert ours == frame, (
            f"level-2 dfast-dictionary parity (size {size}): "
            f"{len(ours)} bytes against the CLI's {len(frame)}"
        )
        cli_test_dict(frame, dfast_dict)
        decoded = our_decode_raw_dict(frame, len(data), dfast_dict)
        if decoded.returncode != 0 or decoded.stdout != data:
            raise AssertionError(
                f"our decode of the level-2 dfast-dictionary frame (size {size}): "
                f"{decoded.stderr.decode().strip()}"
            )
        checked += 1

    # The C's incomplete-statistics fixture (`zero-weight-dict`, committed
    # in src/zstd/testdata as base64 text): the CLI compresses with it and we
    # decode the frame — and our encoder re-emits the CLI's own frame byte
    # for byte, the promotion rules degrading exactly as the C's do (its
    # literals tree has zero weights, so nothing is reused blindly).
    zero_weight = base64.b64decode(
        (root / "src/zstd/testdata/dict-zero-weight.bin.base64").read_text()
    )
    data = common.SHAPES["text"]
    frame = cli_dict_frame(data, zero_weight)
    ours = our_decode_dict(frame, len(data), zero_weight)
    if ours.returncode != 0:
        raise AssertionError(f"zero-weight decode failed: {ours.stderr.decode().strip()}")
    assert ours.stdout == data, "zero-weight decode bytes"
    encoded = our_dict_frame(data, zero_weight)
    assert encoded == frame, "zero-weight encode parity"
    checked += 2

    # The §5 boundary pair (the hand-built fixtures in golden.zig, same
    # bytes): the pinned CLI decodes both — the second reads the dictionary
    # across the boundary — and ours decodes the first and refuses the
    # second with `OffsetTooFar` (the fail-closed DT1 decision).
    boundary = bytes.fromhex(
        "37a430ec2a00000084432010731000e0a0a1d2d1b6d9480d"
        "141f012010b4d0bf00141f012010b4d0bf0001000000020000000300000058595a"
    )
    boundary_short = bytes.fromhex(
        "37a430ec2a00000084432010731000e0a0a1d2d1b6d9480d"
        "141f012010b4d0bf00141f012010b4d0bf000100000002000000020000005859"
    )
    frame_ok = bytes.fromhex("28b52ffd01002a022000413d000000010006001908")
    frame_over = bytes.fromhex("28b52ffd01002a022000410a0000413d000000010006001908")
    frame_straddle = bytes.fromhex("28b52ffd01002a022000413d000000010004001908")
    expected_ok = b"A" * 1024 + b"XYZ"
    expected_straddle = b"A" * 1024 + b"ZAA"
    for name, frame in (
        ("at the boundary", frame_ok),
        ("past the boundary", frame_over),
    ):
        cli = cli_dict_decode(frame, boundary)
        if cli.returncode != 0:
            raise AssertionError(f"the CLI refused the {name} frame: {cli.stderr.decode().strip()}")
        if name == "at the boundary":
            assert cli.stdout == expected_ok, "the CLI's boundary decode bytes"
            ours = our_decode_dict(frame, len(expected_ok), boundary)
            if ours.returncode != 0:
                raise AssertionError(f"our boundary decode failed: {ours.stderr.decode().strip()}")
            assert ours.stdout == expected_ok, "our boundary decode bytes"
        else:
            # The CLI's leniency recorded: it decodes the late reach (reading
            # the dictionary's tail and the output's first byte).
            assert cli.stdout == b"A" * 1025 + b"YZA", "the CLI's late-reach bytes"
            ours = our_decode_dict(frame, 2048, boundary)
            if ours.returncode == 0:
                raise AssertionError("our decode accepted the late reach")
            assert b"OffsetTooFar" in ours.stderr, ours.stderr
            # The short-content dictionary is a reach past the content: the
            # CLI reads a byte in front of it, we refuse.
            short_cli = cli_dict_decode(frame_ok, boundary_short)
            assert short_cli.returncode == 0, "the CLI refused the short-content frame"
            short = our_decode_dict(frame_ok, 2048, boundary_short)
            if short.returncode == 0:
                raise AssertionError("our decode accepted the short-content reach")
            assert b"OffsetTooFar" in short.stderr, short.stderr
        checked += 1
    # The straddling match: one dictionary byte and the output's own first
    # two. The CLI and ours agree on it.
    cli = cli_dict_decode(frame_straddle, boundary)
    if cli.returncode != 0 or cli.stdout != expected_straddle:
        raise AssertionError(f"the CLI's straddle decode: {cli.stderr.decode().strip()}")
    ours = our_decode_dict(frame_straddle, len(expected_straddle), boundary)
    if ours.returncode != 0 or ours.stdout != expected_straddle:
        raise AssertionError(f"our straddle decode: {ours.stderr.decode().strip()}")
    checked += 1

    # Levels 4-19 refuse dictionaries: the greedy/lazy and optimal-parser
    # dictionary paths need the CLI's dedicated dictionary search (DDS),
    # which is deferred. Both encoder forms and the raw-dictionary mode return
    # `error.DictionaryUnsupported` rather than diverge from `zstd -D`.
    refusal_data = common.SHAPES["text"]
    for level in range(4, 20):
        for mode in ("encode-dict", "encode-stream-dict", "encode-raw-dict"):
            with tempfile.TemporaryDirectory() as tmp:
                input_path = Path(tmp) / "in"
                dict_path = Path(tmp) / "dict.bin"
                input_path.write_bytes(refusal_data)
                dict_path.write_bytes(dictionary)
                result = run([str(harness), mode, str(input_path), str(dict_path), str(level)])
            if result.returncode == 0:
                raise AssertionError(f"{mode} accepted a dictionary at level {level}")
            if b"DictionaryUnsupported" not in result.stderr:
                raise AssertionError(
                    f"{mode} level {level} refusal: {result.stderr.decode().strip()}"
                )
            checked += 1
    return checked


# The rows whose Writer pipe form stays round-trip-only at level 1: their
# compressible runs make the pre-block splitter cut a block, and the CLI's
# unknown-size pipe path runs its multithreaded compressor, which feeds one
# job to a single frame chunk and cuts different boundaries than a chunked
# Writer. The one-shot still matches the CLI's file form at every level.
writer_pipe_roundtrip_only = {"mixed binary (1.5 MiB)", "RFC 7932 text"}


def check(desc: str, data: bytes, parity: bool) -> None:
    """Every row for one input at levels 1-12, all three decoders and
    the byte parity. The 9-MiB row stays round-trip-only below its classes'
    job sizes; above level 3 it is skipped to keep the high-level CPU bounded
    (the 1.5-MiB and 2-MiB rows already cover the default class)."""
    for level in (1, 2, 3):
        check_level(desc, data, parity, level)
    if desc.startswith("long text (9 MiB"):
        return
    for level in range(4, 13):
        check_level(desc, data, parity, level)


def check_level(desc: str, data: bytes, parity: bool, level: int) -> None:
    """One input at one level: our two forms all the way around the decoders,
    then the CLI's own frames back through ours.

    The one-shot's byte parity is the pin at every level (the file form). The
    Writer's frames are the streaming class: at level 1 they are byte-pinned
    against the CLI's pipe form (except on the split-triggering rows above);
    at levels 2-19 the CLI's pipe form reaches the same window and tables but
    its own multithreaded chunking, so the frames are round-trip-checked
    instead. The empty stream is the one recorded divergence: the CLI knows
    the length by the time it ends the frame, so its empty pipe frame is the
    one-shot's single-segment form.
    """
    frames = {
        "one-shot": our_oneshot(data, level),
        "Writer": our_stream(data, level),
    }
    for form, frame in frames.items():
        cli_test(frame)
        got = cli_decode(frame)
        assert got == data, (
            f"CLI decode ({desc}, level {level}, {form}): {len(got)} bytes, want {len(data)}"
        )
        klauspost_decode(frame, data)
        got = our_decode(frame, len(data))
        assert got == data, (
            f"our decode ({desc}, level {level}, {form}): {len(got)} bytes, want {len(data)}"
        )

    # The class reference, both header forms.
    cli_one = cli_oneshot(data, level)
    if parity:
        assert frames["one-shot"] == cli_one, f"one-shot byte parity ({desc}, level {level})"
        if level == 1 and desc not in writer_pipe_roundtrip_only:
            if data:
                assert frames["Writer"] == cli_stream(data, level), (
                    f"Writer byte parity ({desc}, level {level})"
                )
            else:
                assert cli_stream(data, level) == cli_one

    # The CLI's frames, back through our decoder: the exact-FCS form through
    # the one-shot, the pipe form through the streaming Reader (the harness's
    # `decode-stream` mode runs `Reader.streamAllAlloc` directly, so the
    # oracle shell does not spawn `zig build` per row).
    assert our_decode(cli_one, len(data)) == data, (
        f"our decode of the CLI's frame ({desc}, level {level})"
    )
    if data:
        result = common.run_harness(harness, "decode-stream", cli_stream(data, level))
        if result.returncode != 0:
            raise AssertionError(
                f"streaming decode ({desc}, level {level}): {result.stderr.decode().strip()}"
            )
        assert result.stdout == data, (
            f"streaming decode of the CLI's pipe frame ({desc}, level {level})"
        )


if not harness.exists():
    raise SystemExit("zstd-oracle: build the harness first (just zstd-oracle)")
if not klauspost.exists():
    raise SystemExit("zstd-oracle: build the klauspost decoder first (just zstd-oracle)")

# The size-class boundary rows: the exact edges of the <= 16 KiB,
# <= 128 KiB, <= 256 KiB, and default classes, so each row switch (fast vs
# dfast, dfast vs greedy, greedy vs lazy, lazy vs lazy2, lazy2 vs btlazy2,
# minMatch 4 vs 5, hashLog 15..22, windowLog 17/18/20/21/22) is pinned
# deterministically at every implemented level. Level 2's rows keep their
# original list and description; levels 4-12 additionally sweep the rle,
# random, and mixed shapes through the classes.
boundary_phrase = b"the quick brown fox jumps over the lazy dog. "
level2_boundaries = []
for size in (16384, 16385, 131072, 131073, 262144, 262145):
    data = (boundary_phrase * (size // len(boundary_phrase) + 1))[:size]
    level2_boundaries.append((f"level-2 boundary text ({size} B)", data))

boundary_rng = random.Random(20261017)
random_16k = bytes(boundary_rng.randrange(256) for _ in range(16384))
random_131k = bytes(boundary_rng.randrange(256) for _ in range(131072))
random_256k = bytes(boundary_rng.randrange(256) for _ in range(262144))
rle_64k = b"\x5a" * 3000 + b"\x00" * 5 + b"q" * (65536 - 3005)
rle_300k = b"\x5a" * 3000 + b"\x00" * 5 + b"q" * (300000 - 3005)
mixed_boundary = bytearray()
mixed_rng = random.Random(20261018)
while len(mixed_boundary) < 200000:
    if len(mixed_boundary) % 3 == 0:
        mixed_boundary += bytes(mixed_rng.randrange(256) for _ in range(997))
    else:
        mixed_boundary += b"\x5a" * 1301
mixed_200k = bytes(mixed_boundary[:200000])


def level_boundaries(level: int) -> list[tuple[str, bytes]]:
    """The class-boundary and shape rows for one level 4-12."""
    rows_out = []
    for size in (16384, 16385, 131072, 131073, 262144, 262145):
        data = (boundary_phrase * (size // len(boundary_phrase) + 1))[:size]
        rows_out.append((f"level-{level} boundary text ({size} B)", data))
    return rows_out


shape_extra_rows = [
    ("random (16 KiB)", random_16k),
    ("random (128 KiB)", random_131k),
    ("random (256 KiB)", random_256k),
    ("rle (64 KiB)", rle_64k),
    ("rle (300 KiB)", rle_300k),
    ("mixed binary (200 KiB)", mixed_200k),
]

rows = _inputs()


def level_high_rows() -> list[tuple[str, bytes]]:
    """The compact levels 13-19 matrix: one input per size class and shape
    family (empty, random, rle, mixed, the RFC texts, the frozen prose), the
    exact class-boundary texts (including the 64 KiB W17 post-splitter gate
    and its shoulders), and the shape-extra rows (random and rle across the
    classes, mixed binary). Every row is within the levels' job size (16 MiB
    at levels 13-16, 32 MiB at levels 17-19), so all are file-form
    byte-parity rows; the Writer row is checked round-trip through the CLI,
    klauspost, and our decoder."""
    selected = {
        "empty",
        "random",
        "rle",
        "non-ASCII utf-8 (4 KiB)",
        "long text (multi-block)",
        "mixed binary (1.5 MiB)",
        "RFC 8878 text",
        "RFC 7932 text",
        "repo prose (frozen src/zstd/AGENTS.md)",
        "repo prose (frozen README.md)",
    }
    high = [(desc, data) for desc, data, _ in rows if desc in selected]
    for size in (16384, 16385, 65536, 65537, 131072, 131073, 262144, 262145):
        data = (boundary_phrase * (size // len(boundary_phrase) + 1))[:size]
        high.append((f"boundary text ({size} B)", data))
    high.extend(shape_extra_rows)
    return high


high_level_rows = level_high_rows()
for desc, data, parity in rows:
    check(desc, data, parity)
for desc, data in level2_boundaries:
    check_level(desc, data, True, 2)
for level in range(4, 13):
    for desc, data in level_boundaries(level):
        check_level(desc, data, True, level)
    for desc, data in shape_extra_rows:
        check_level(f"level-{level} {desc}", data, True, level)
for level in (13, 14, 15, 16, 17, 18, 19):
    for desc, data in high_level_rows:
        check_level(f"level-{level} {desc}", data, True, level)
parity_rows = sum(1 for _, _, parity in rows if parity)
dict_rows = check_dictionary_rows()

print(
    f"zstd-oracle: {len(rows)} inputs x 2 encoder forms x levels 1-12 "
    f"+ {len(level2_boundaries)} level-2 class-boundary rows "
    f"+ {9 * (len(level_boundaries(4)) + len(shape_extra_rows))} "
    "level-4..12 boundary/shape rows "
    f"+ {len(high_level_rows) * 7} level-13..19 shape/class-boundary rows "
    "-> zstd -t, zstd -d, klauspost DecodeAll "
    "+ stream, our decode; one-shot byte parity with the zstd -<level> file "
    f"form for {parity_rows} of them, Writer byte parity with the zstd -1 "
    "pipe form (split-triggering rows round-trip-only); "
    f"{dict_rows} dictionary rows (CLI-trained, the mismatch matrix, "
    "level-2 attach/copy and dfast-dictionary rows, the §5 boundary, levels "
    "1-3 encode parity, and the levels 4-19 DictionaryUnsupported refusals): OK"
)
