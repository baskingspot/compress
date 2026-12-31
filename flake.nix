{
  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    flake-parts.follows = "baskingspot/flake-parts";
    baskingspot = {
      url = "github:baskingspot/nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    inputs@{ flake-parts, ... }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      # imports and inputsFrom below mirror each other on the one toolchain
      # version the tree builds, tests, and formats under.
      imports = with inputs.baskingspot.flakeModules; [
        base
        shed
        docs
        zig."0.17"
      ];

      perSystem =
        {
          pkgs,
          lib,
          config,
          ...
        }:
        let
          # liblz4 1.10.0 is the byte-parity reference for the LZ4 HC and
          # frame oracles: the port follows v1.10.0 and levels 2-12 match it
          # byte for byte. Nixpkgs moved to 1.11.1, which changed level-12
          # output, so hold the reference at 1.10.0 with the CVE-2025-62813
          # patch nixpkgs carried for that release.
          lz4_1_10 = pkgs.lz4.overrideAttrs (_: {
            version = "1.10.0";
            src = pkgs.fetchFromGitHub {
              owner = "lz4";
              repo = "lz4";
              tag = "v1.10.0";
              hash = "sha256-/dG1n59SKBaEBg72pAWltAtVmJ2cXxlFFhP+klrkTos=";
            };
            patches = [
              (pkgs.fetchpatch {
                name = "CVE-2025-62813.patch";
                url = "https://github.com/lz4/lz4/commit/f64efec011c058bd70348576438abac222fe6c82.patch";
                hash = "sha256-qOvK0A3MGX14WdhThV7m4G6s+ZMP6eA/07A2BY5nesY=";
              })
            ];
          });

          packages =
            (with pkgs; [
              uv
              # nixpkgs' goperf is the golang.org/x/perf package. It supplies the
              # benchstat that the bench recipes use.
              goperf
              pv
              # The bench/ fleet harness (bench/README.md): opentofu reads the
              # shared fleet stack's outputs; go builds the klauspost competitor
              # driver; cmake configures the zlib-ng competitor build.
              opentofu
              go
              cmake
              # The lz4 oracle's third reference implementation is a small Rust
              # binary over lz4_flex (`just lz4-oracle`). The crate is pinned by
              # scripts/lz4_flex/Cargo.lock and the recipe builds with `--locked`,
              # so the toolchain version does not move the reference.
              cargo
              rustc
              # The 32-bit proof lane (`just check-32`): wasmtime runs the
              # wasm32-wasi probe where the large-total wraps are observable.
              wasmtime
              # The conformance lanes' reference CLI (brotli-notes.md's verified
              # incantations): nixpkgs' brotli, admitted from 1.2.0 up.
              brotli
              # The conformance lanes' reference CLIs (zstd-notes.md's verified
              # incantations, the gzip oracle's streaming rows): the flake pins
              # the oracles, not the box. zlib-the-library needs no system dep —
              # the Python oracles ride CPython's bundled zlib, and the
              # competitor arms are sha-pinned tarballs the harness builds
              # itself with zig cc.
              zstd
              gzip
              # The codec expansion's oracle CLIs: lz4 (frame and HC), bzip2,
              # and xz.
              lz4_1_10
              bzip2
              xz
              # The bench harness reaches boxes through SSM; ec2bench needs
              # the session-manager-plugin on PATH.
              ssm-session-manager-plugin
            ])
            # `just test-be` runs the unit tests on a big-endian target;
            # qemu-user builds only for Linux hosts.
            ++ lib.optionals pkgs.stdenv.hostPlatform.isLinux [ pkgs.qemu-user ];

          env = {
            UV_PYTHON = "${pkgs.python315}/bin/python3";
            UV_PYTHON_DOWNLOADS = "never";
            # `just lz4-oracle`'s C seat. Pinning 3.14 lets uv install a
            # prebuilt lz4 4.4.5 wheel instead of compiling the sdist on
            # every run; the devshell's default 3.15 works too, it just
            # builds from source. Literal python314, not a UV_PYTHON
            # follower: revisit this pin when that moves.
            LZ4_ORACLE_PYTHON = "${pkgs.python314}/bin/python3";
          };
        in
        {
          devShells.default = pkgs.mkShell {
            inputsFrom = [
              config.devShells.base
              config.devShells.shed
              config.devShells.docs
              config.devShells."zig-0-17"
            ];
            inherit packages env;
          };
        };
    };
}
