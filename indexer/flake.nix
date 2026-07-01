{
  description = "bluesky indexer in rust";

  inputs = {
    flake-utils.url = "github:numtide/flake-utils";
    nixpkgs.url = "github:nixos/nixpkgs";
    fenix = {
      url = "github:nix-community/fenix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      fenix,
      flake-utils,
    }:
    flake-utils.lib.eachDefaultSystem (
      system:
      let
        pkgs = import nixpkgs {
          inherit system;
          overlays = [
            fenix.overlays.default
          ];
          config.allowUnfree = true;
        };

        lib = pkgs.lib;

        fenixPkgs = fenix.packages.${system};
        rustToolchain = fenixPkgs.combine [
          fenixPkgs.stable.toolchain
          (fenixPkgs.stable.withComponents [
            "cargo"
            "clippy"
            "rust-src"
            "rustc"
            "rustfmt"
          ])
        ];

        # Prebuilt SurrealDB binary fetched from upstream GitHub releases.
        # Do NOT use pkgs.surrealdb here: SurrealDB >= 2.0 is BSL-1.1 licensed
        # and cache.nixos.org cannot redistribute the binary, so it forces a
        # ~10 minute from-source build. The release tarball is a static musl
        # binary, so we just fetch and patch it (~5 seconds).
        surrealdbPrebuilt =
          let
            version = "2.6.1";
          in
          pkgs.stdenv.mkDerivation {
            pname = "surrealdb";
            inherit version;
            src = pkgs.fetchurl {
              url = "https://github.com/surrealdb/surrealdb/releases/download/v${version}/surreal-v${version}.linux-amd64.tgz";
              sha256 = "a99ccfbc3b9a6adb32f8e0102011dcf72e1597a36b5bd3c9d95269313da3dd72";
            };
            nativeBuildInputs = [ pkgs.autoPatchelfHook ];
            buildInputs = [ pkgs.stdenv.cc.cc.lib ];
            dontConfigure = true;
            dontBuild = true;
            sourceRoot = ".";
            installPhase = ''
              runHook preInstall
              mkdir -p $out/bin
              install -Dm755 surreal $out/bin/surreal
              runHook postInstall
            '';
          };
      in
      {
        name = "indexer-rust";

        devShells.default = pkgs.mkShell {
          LIBCLANG_PATH = "${pkgs.libclang.lib}/lib";
          RUST_SRC_PATH = "${rustToolchain}/lib/rustlib/src/rust/library";
          LD_LIBRARY_PATH = lib.makeLibraryPath [
            pkgs.libgcc.lib
            pkgs.openssl
          ];

          # Tools you run during development.
          packages = [
            rustToolchain
            surrealdbPrebuilt

            pkgs.openssl
            pkgs.pkg-config
            pkgs.clang

            # Utilities used by the shellHook start-db-bg health check.
            pkgs.curl
          ];

          # Libraries the project links against at build time.
          buildInputs = [
            pkgs.openssl
          ];

          shellHook = ''
            # Ephemeral directory for the SurrealDB rocksdb store. Fresh on every
            # boot, so reindexing starts from scratch each session.
            export SURREAL_DATA_DIR="''${SURREAL_DATA_DIR:-/tmp/surreal-indexer-db}"
            mkdir -p "$SURREAL_DATA_DIR"

            # Convenience wrapper to start a dev SurrealDB in the background.
            # Uses rocksdb so data survives process restarts within the same
            # session (use SURREAL_DATA_DIR=memory to run fully in-memory).
            start-db() {
              local data="''${SURREAL_DATA_DIR:-memory}"
              if [[ "$data" == "memory" ]]; then
                data="memory"
              else
                data="rocksdb://$data"
              fi
              echo "Starting SurrealDB ($data) on 127.0.0.1:8000 ..."
              surreal start \
                --user root --pass surrealroot \
                --bind 127.0.0.1:8000 \
                "$data"
            }

            # Start SurrealDB detached, wait for it to accept connections.
            start-db-bg() {
              (
                surreal start \
                  --user root --pass surrealroot \
                  --bind 127.0.0.1:8000 \
                  "rocksdb://''${SURREAL_DATA_DIR:-/tmp/surreal-indexer-db}" \
                  > "''${SURREAL_DATA_DIR:-/tmp/surreal-indexer-db}.log" 2>&1 &
              )
              # SurrealDB is usually up well under a second on rocksdb.
              for i in {1..30}; do
                if curl -sf http://127.0.0.1:8000/health >/dev/null 2>&1; then
                  echo "SurrealDB is up at ws://127.0.0.1:8000"
                  return 0
                fi
                sleep 0.2
              done
              echo "SurrealDB did not become healthy in time; check the log:" >&2
              echo "  $(realpath "''${SURREAL_DATA_DIR:-/tmp/surreal-indexer-db}.log")" >&2
              return 1
            }

            stop-db() {
              pkill -f "surreal start --user root --pass surrealroot" && \
                echo "SurrealDB stopped." || echo "SurrealDB was not running."
            }

            cat <<EOF
 indexer dev shell ready.
   SURREAL_DATA_DIR = $SURREAL_DATA_DIR  (set to 'memory' for an in-memory DB)
   start-db         – run SurrealDB in the foreground on 127.0.0.1:8000
   start-db-bg      – start SurrealDB in the background and wait until ready
   stop-db          – stop the backgrounded SurrealDB
   indexer run cmd  – cargo run --release -- --db ws://127.0.0.1:8000 \\
                       --username root --password surrealroot
EOF
          '';
        };

        formatter = pkgs.nixfmt-rfc-style;
      }
    );
}
