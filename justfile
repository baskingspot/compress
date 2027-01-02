# compress: compression codecs for Zig. `just --list` shows the recipes.

# The EC2 benchmark harness (bench/README.md) shares fastmem's IAM user and
# launch templates (see bench.toml), so its recipes run under that AWS profile.
export AWS_PROFILE := env("AWS_PROFILE", "baskingspot-bench")

# The one test that allocates about 4 GiB: zstd's over-4-GiB scale check. The
# local gate skips it; `test-giant` runs it, and CI runs that.
skip_giant := "4 GiB"

[private]
default:
    @just --list

[doc("Unit tests for every codec, under the testingx plain-text runner. Skips `test-giant`")]
[group("test")]
test:
    TESTINGX_SKIP="{{ skip_giant }}" TESTINGX_FORMAT=verbose zig build test

[doc("Unit tests (safe): the option matrix, because lazy analysis hides code that only instantiates in optimized modes")]
[group("test")]
test-safe:
    TESTINGX_SKIP="{{ skip_giant }}" zig build test -Doptimize=safe --summary all

[doc("Unit tests (fast)")]
[group("test")]
test-fast:
    TESTINGX_SKIP="{{ skip_giant }}" zig build test -Doptimize=fast --summary all

[doc("The scale tests the rest skip: zstd's over-4-GiB source. It allocates about 4 GiB, so a local run needs the memory to spare and CI runs it")]
[group("test")]
test-giant:
    zig build test -Doptimize=safe --summary all

[doc("Unit tests on a big-endian target, s390x under qemu-user. Safe mode, because debug under emulation outruns the runner's timeout")]
[group("test")]
test-be:
    TESTINGX_SKIP="{{ skip_giant }}" zig build test -Dtarget=s390x-linux-musl -fqemu -Doptimize=safe --summary all

[doc("Fuzz every codec's targets for an iteration budget with a K, M, or G suffix, for example `just fuzz 1M`. The budget is per fuzz target. Safe only, because a debug fuzz run hits ziglang/zig#30655. Fails when the fuzzer reports a failure even though `zig build` exits 0 (baskingspot/testingx#9)")]
[group("test")]
fuzz LIMIT="10M" TIMEOUT="10m":
    just fuzz-run "{{ LIMIT }}" "{{ TIMEOUT }}"

# Zig 0.17.1 exits 0 when a fuzz target *returns an error*: only a panic fails
# the step. Every invariant in these targets is an `expect`, so a campaign that
# finds a real violation would print one line and look green. The wrapper reads
# the output as well as the status. Same shape as http's `fuzz-run`.
[doc("Run fuzz with an iteration budget and timeout, and fail when the output reports a violation while zig build exits 0. Same shape as http's fuzz-run")]
[group("test")]
fuzz-run LIMIT TIMEOUT:
    #!/usr/bin/env bash
    set -uo pipefail
    log=$(mktemp)
    trap 'rm -f "${log}"' EXIT
    timeout --kill-after=5s "{{ TIMEOUT }}" zig build test -Doptimize=safe -Dfuzz --fuzz="{{ LIMIT }}" 2>&1 | tee "${log}"
    statuses=("${PIPESTATUS[@]}")
    status=${statuses[0]}
    tee_status=${statuses[1]:-0}
    if [[ ${tee_status} -ne 0 ]]; then
        echo "fuzz-run: tee failed (${tee_status}); the log is incomplete" >&2
        exit 1
    fi
    if [[ ${status} -eq 124 ]]; then
        echo "fuzz-run: timed out after {{ TIMEOUT }}" >&2
        exit 124
    fi
    if [[ ${status} -ne 0 ]]; then
        exit "${status}"
    fi
    if grep -Eq 'failed with error\.|terminated with signal|input saved to ' "${log}"; then
        echo "fuzz-run: fuzzer reported a failure while zig build exited 0" >&2
        exit 1
    fi
    if ! grep -q '======= FUZZING REPORT =======' "${log}"; then
        echo "fuzz-run: no fuzzing report in the output" >&2
        exit 1
    fi

[doc("Lint Zig, Python, Nix, Markdown, the workflows, and this justfile: ziglint, the ast-grep rules, ziglint fmt, ruff, ty, nix fmt, oxfmt, actionlint, zizmor, and just --fmt. Also the README's Zig samples, which it type-checks")]
[group("lint")]
lint:
    ziglint
    baskingspot-lint src
    ziglint fmt --check src build.zig demo examples bench docs/examples
    uv run scripts/check_binary_files.py
    uv run scripts/check_readme_fences_test.py
    uv run scripts/check_readme_fences.py
    uvx ruff check --line-length 100 scripts
    uvx ruff format --check --line-length 100 scripts
    uvx ty check scripts
    nix fmt -- --ci
    oxfmt --check README.md AGENTS.md docs/content
    actionlint
    zizmor .
    just --fmt --check

[doc("Format everything lint checks")]
[group("lint")]
fmt:
    ziglint fmt src build.zig demo examples bench docs/examples
    uvx ruff format --line-length 100 scripts
    nix fmt
    oxfmt README.md AGENTS.md docs/content
    just --fmt

[doc("Compile-only gate on the support tier: x86_64-linux, aarch64-linux, and aarch64-macos. Every other target is best effort in CI only")]
[group("test")]
check-baseline:
    just check-target x86_64-linux
    just check-target aarch64-linux
    just check-target aarch64-macos

[doc("Compile the test binary for one target without running it, such as `just check-target x86-linux`. This remains available for every target")]
[group("test")]
check-target TARGET:
    zig build check -Dtarget={{ TARGET }}

[doc("Compile only the library object for one target. The weekly workflow uses this for arm-linux and riscv64-linux")]
[group("test")]
check-lib TARGET:
    zig build check-lib -Dtarget={{ TARGET }}

[doc("Decode very large streams on a 32-bit target, with wasm32-wasi under wasmtime: the zstd probe's frames and the brotli probe's streams over 4 GiB")]
[group("test")]
check-32:
    zig build probe32
    wasmtime zig-out/bin/zstd-probe32.wasm
    wasmtime zig-out/bin/brotli-probe32.wasm

[doc("The gate: the debug, safe, and fast test suites")]
[group("ci")]
check: test test-safe test-fast

[doc("Everything a local run needs: the gate, lint, the support-tier compile gate, the bench harness, and the docs build. CI adds the best-effort lanes")]
[group("ci")]
ci: check lint check-baseline bench-check doc

[private]
api:
    docgen --root src/root.zig --title compress --repo-url https://github.com/baskingspot/compress --rev main --format json --out docs/data

[doc("Build the site into zig-out/site/compress/: the guide (Zola, from docs/), the API reference (docgen JSON rendered by the theme's api.html) under api/, and the static marks. The router in baskingspot/site serves /compress/... from it")]
[group("docs")]
doc: api
    baskingspot-docs build compress

[doc("Edit the site with live reload (http://127.0.0.1:1111)")]
[group("docs")]
guide: api
    baskingspot-docs serve compress

[doc("Deploy the rendered site to Cloudflare as an assets-only Worker (config in wrangler.jsonc). Needs CLOUDFLARE_API_TOKEN in the environment, plus CLOUDFLARE_ACCOUNT_ID if the token can see more than one account")]
[group("docs")]
doc-deploy: doc
    wrangler deploy

[doc("Check gzip against python3's zlib, CPython's gzip module, and the gzip and gunzip CLIs")]
[group("conformance")]
gzip-oracle:
    zig build gzip-oracle-harness
    uv run scripts/gzip_oracle.py

[doc("Check zlib against python3's zlib in both directions, including the FDICT refusal")]
[group("conformance")]
zlib-oracle:
    zig build zlib-oracle-harness
    uv run scripts/zlib_oracle.py

[doc("Check flate, raw deflate, against python3's zlib in both directions, and level 6 against klauspost/compress byte for byte")]
[group("conformance")]
flate-oracle:
    zig build flate-oracle-harness
    go build -C scripts/klauspost_flate -o ../../zig-out/bin/flate-klauspost .
    uv run scripts/flate_oracle.py

[doc("Check snappy framed streams against klauspost/compress's snappy-compatible s2, both directions")]
[group("conformance")]
snappy-oracle:
    zig build snappy-oracle-harness
    go build -C scripts/snappy_klauspost -o ../../zig-out/bin/snappy-klauspost .
    uv run scripts/snappy_oracle.py

[doc("Check LZ4 blocks, HC levels 2-12, and frames against pierrec/lz4, liblz4 1.10.0, python lz4, lz4_flex, and the lz4 CLI in both directions")]
[group("conformance")]
lz4-oracle:
    zig build lz4-oracle-harness
    go build -C scripts/lz4_go -o ../../zig-out/bin/lz4-go .
    cargo build --locked --release --manifest-path scripts/lz4_flex/Cargo.toml --target-dir zig-out/cargo
    cp zig-out/cargo/release/lz4-flex-oracle zig-out/bin/lz4-flex
    cc -O2 scripts/lz4_c/main.c -llz4 -o zig-out/bin/lz4-c
    uv run --python "${LZ4_ORACLE_PYTHON:?set by the devshell}" --with lz4==4.4.5 scripts/lz4_oracle.py

[doc("Check zstd against the reference CLI and klauspost/compress. klauspost makes the strict Window_Size check that the C decoder does not")]
[group("conformance")]
zstd-oracle:
    zig build zstd-oracle-harness
    go build -C scripts/zstd_klauspost -o ../../zig-out/bin/zstd-klauspost .
    uv run scripts/zstd_oracle.py

[doc("Check the xz decoder against the reference xz CLI and Python lzma: presets, the Check matrix, dictionary and property corners, multi-Stream files, the curated fixtures, and a corruption and truncation battery")]
[group("conformance")]
xz-oracle:
    zig build xz-oracle-harness
    uv run scripts/xz_oracle.py
[doc("Check bzip2 against python3's bz2 (libbz2 1.0.8), the bzip2 CLI, and Go's compress/bzip2 in both directions: encode byte parity at levels 1-9, decode rows over levels 1-9, the boundary streams, truncations, and the corruption matrix")]
[group("conformance")]
bzip2-oracle:
    zig build bzip2-oracle-harness
    go build -C scripts/bzip2_go -o ../../zig-out/bin/bzip2-go .
    uv run scripts/bzip2_oracle.py

[doc("Check brotli against the reference CLI, brotli 1.2.0 or newer, and andybalholm/brotli, in both directions: decode the CLI's streams, and encode at quality 3 with byte parity to the CLI's file form")]
[group("conformance")]
brotli-oracle:
    zig build brotli-oracle-harness
    go build -C scripts/brotli_go -o ../../zig-out/bin/brotli-go .
    uv run scripts/brotli_oracle.py

[doc("Compile the fleet benchmark driver without a corpus or AWS credentials")]
[group("bench")]
check-fleet-bench:
    zig build fleet-bench -Doptimize=fast

[doc("Generate the benchmark corpus in bench/corpus-gen/ and verify it against bench/corpus/SHA256SUMS")]
[group("bench")]
corpus:
    zig build corpus

[doc("Local benchmarks with testingx. The numbers are not claims")]
[group("bench")]
bench *ARGS:
    zig build bench -- {{ ARGS }}

[doc("Record a fleet run's absolute throughput in docs/slop/results/scorecard-<date>.json, for example `just scorecard 20261017T115529Z-encoder-seats`")]
[group("bench")]
scorecard RUN:
    uv run --project bench python bench/scorecard.py {{ RUN }}

[doc("Regenerate the light and dark throughput charts in docs/static/ from the newest scorecard")]
[group("bench")]
plot:
    uv run --project bench python bench/plot_throughput.py

[doc("Run a codec's example CLI, for example `just example snappy encode README.md > out`")]
[group("dev")]
example CODEC *ARGS:
    zig build -Doptimize=fast example-{{ CODEC }} -- {{ ARGS }}

[doc("Build the browser demo and serve it at http://127.0.0.1:8080")]
[group("dev")]
wasm-demo:
    zig build wasm-demo
    python3 -m http.server 8080 --bind 127.0.0.1 --directory zig-out/demo

[doc("Remove build artifacts")]
[group("dev")]
clean:
    rm -rf zig-out .zig-cache zig-pkg bench/zig-out bench/.zig-cache bench/zig-pkg

[doc("Run any harness command, for example `just b ls`, `just b up c8g --ttl 2h`, or `just b analyze RUN_DIR`")]
[group("harness")]
[working-directory("bench")]
b *ARGS:
    uv run bench {{ ARGS }}

[doc("Launch boxes, for example `just bench-up c8g c7i`. With no targets it launches every target")]
[group("harness")]
[working-directory("bench")]
bench-up *TARGETS:
    uv run bench up {{ if TARGETS == "" { "c7i c8i c7a c8a c7g c8g c9g" } else { TARGETS } }}

[doc("Terminate every box with this project's tag, including boxes the fastmem repo launched")]
[group("harness")]
[working-directory("bench")]
bench-down:
    uv run bench down --all

[doc("Show the running boxes")]
[group("harness")]
[working-directory("bench")]
bench-ls:
    uv run bench ls

[doc("Run the correctness gate on every running box (bench/README.md)")]
[group("harness")]
[working-directory("bench")]
bench-test *ARGS:
    uv run bench test {{ ARGS }}

[doc("Measure on every running box, for example `just bench-run --up --rounds 5 --label base`")]
[group("harness")]
[working-directory("bench")]
bench-run *ARGS:
    uv run bench run {{ ARGS }}

[doc("Compile the fleet benchmark driver and check the Python harness")]
[group("harness")]
[working-directory("bench")]
bench-check: check-fleet-bench
    uv lock --check
    uv run ruff check .
    uv run ruff format --check .
    uv run ty check
