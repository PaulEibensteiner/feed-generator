{
  description = "Bluesky Feed Generator - NixOS modules and development environment";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
    fenix = {
      url = "github:nix-community/fenix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      flake-utils,
      fenix,
    }:
    {
      # NixOS modules that can be imported in your /etc/nixos/flake.nix
      nixosModules = {
        surrealdb-feed = import ./nixos/modules/surrealdb.nix;
        indexer-feed = import ./nixos/modules/indexer.nix;
        feed-generator = import ./nixos/modules/feed-generator.nix;

        # Combined module that enables all services with sensible defaults
        default = { config, lib, ... }:
        with lib;
        {
          imports = [
            self.nixosModules.surrealdb-feed
            self.nixosModules.indexer-feed
            self.nixosModules.feed-generator
          ];

          config = mkIf config.services.feed-generator.enable {
            # Configure all three services to work together
            services.surrealdb-feed = {
              enable = true;
              port = 8000;
              user = "root";
              pass = "surrealroot";  # Use a stronger password in production!
              openFirewall = false;  # Set to true if accessing from outside
            };

            services.indexer-feed = {
              enable = true;
              db = "ws://127.0.0.1:8000";
              username = "root";
              password = "surrealroot";
              mode = "jetstream";
              verbosity = 1;
            };

            services.feed-generator = {
              enable = true;
              port = 8080;
              surrealdbHost = "127.0.0.1";
              surrealdbPort = 8000;
              surrealdbUser = "root";
              surrealdbPassword = "surrealroot";
              workers = 1;  # Increase for production
              openFirewall = true;  # Open to the world for ATProto access
            };

            networking.firewall.allowedTCPPorts = [ 8080 ];
          };
        };
      };

      # Example NixOS configuration for production
      nixosConfigurations.feed-server = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          self.nixosModules.default
          ({ config, lib, ... }: {
            # Production-specific overrides
            services.surrealdb-feed.pass = "CHANGE_ME_STRONG_PASSWORD";
            services.feed-generator.workers = 4;
            system.stateVersion = "24.11";
          })
        ];
      };
    } // flake-utils.lib.eachDefaultSystem (
      system:
      let
        pkgs = import nixpkgs {
          inherit system;
          overlays = [
            fenix.overlays.default
          ];
          config.allowUnfree = true;
        };

        # Rust toolchain from fenix - use stable (no ICE bugs)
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

        # Python environment - use uv for package management
        # Only provide base Python, let uv handle the rest
        pythonEnv = pkgs.python312.withPackages (
          ps: with ps; [
            setuptools
            pip
          ]
        );

        # Prebuilt SurrealDB binary fetched from upstream GitHub releases.
        #
        # Why we don't use pkgs.surrealdb here:
        # SurrealDB >= 2.0 is BSL-1.1 licensed, and cache.nixos.org is not
        # allowed to redistribute BSL binaries. As a result, pkgs.surrealdb
        # always falls back to a ~10 minute from-source build of SurrealDB
        # and all of its Rust dependencies. The upstream release tarball is
        # a static musl binary, so we just download and patch it (seconds).
        surrealdbPrebuilt =
          let
            version = "2.6.1";
          in
          pkgs.stdenv.mkDerivation {
            pname = "surrealdb";
            inherit version;
            # Note: filename has 'v' prefix in front of version (surreal-v2.6.1...)
            src = pkgs.fetchurl {
              url = "https://github.com/surrealdb/surrealdb/releases/download/v${version}/surreal-v${version}.linux-amd64.tgz";
              # sha256 published on the v2.6.1 GitHub release page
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
        # Development shell for the entire project
        #
        # Attribute placement in mkShell:
        #   - packages: tools you EXECUTE (rust, surreal, uv, curl, clang, pkg-config)
        #   - buildInputs: libraries/headers your code LINKS AGAINST (openssl)
        # See https://nixos.org/manual/nixpkgs/stable/#sec-pkgs-mkShell
        devShells.default = pkgs.mkShell {
          LIBCLANG_PATH = "${pkgs.libclang.lib}/lib";
          RUST_SRC_PATH = "${rustToolchain}/lib/rustlib/src/rust/library";
          LD_LIBRARY_PATH = pkgs.lib.makeLibraryPath [
            pkgs.libgcc.lib
            pkgs.openssl
          ];

          # Tools you run during development.
          packages = [
            # npm
            pkgs.nodejs            # Provides node and npm

            # Rust toolchain (cargo, rustc, clippy, rustfmt, ...)
            rustToolchain

            # Python and uv (project's Python deps are managed by uv, not nix)
            pythonEnv
            pkgs.uv

            # C toolchain needed to build native Python/Rust extensions
            pkgs.pkg-config
            pkgs.clang

            # SurrealDB for manual testing (prebuilt upstream binary, ~5s to fetch)
            surrealdbPrebuilt

            # Utilities
            pkgs.curl
            pkgs.jq
          ];

          # Libraries the project links against at build time.
          buildInputs = [
            pkgs.openssl
          ];

          shellHook = ''
            # Create a local directory for global npm installations
            export NPM_CONFIG_PREFIX="$PWD/.npm-global"
            export PATH="$PWD/.npm-global/bin:$PATH"

            # Automatically install surql-fmt if missing
            if ! command -v surql-fmt &> /dev/null; then
              echo "Installing @surrealdb/surql-fmt..."
              npm install -g @surrealdb/surql-fmt
            fi

            echo "SurrealDB formatting environment loaded!"
            echo "npm version: $(npm --version)"
            echo "surql-fmt version: $(surql-fmt --version)"

            # Ephemeral SurrealDB for development
            export SURREAL_DATA_DIR="''${SURREAL_DATA_DIR:-/tmp/surreal-feed-dev}"
            mkdir -p "$SURREAL_DATA_DIR"

            # Start SurrealDB helper
            start-db() {
              data="rocksdb://$SURREAL_DATA_DIR"
              echo "Starting SurrealDB ($data) on 127.0.0.1:8000 ..."
              surreal start \
                --user root --pass surrealroot \
                --bind 127.0.0.1:8000 \
                "$data"
            }

            # check db status
            check-db() {
              echo 'Checking SurrealDB health...' && curl -sf http://127.0.0.1:8000/health && echo 'SURREAL running' || echo 'SURREAL down'
            }

            run-query() {
              cat "$1" \
                | tr '\n' ' ' \
                | surreal sql \
                --namespace $SURREAL_NS \
                --database $SURREAL_DB \
                --username $SURREAL_USER \
                --password $SURREAL_PASS \
                --hide-welcome
            }

            # check indexer status
            check-indexer() {
              pgrep -x "indexer" > /dev/null && echo "running" || echo "not running"
            }

            # check generator status
            check-generator() {
              echo "Checking Feed Generator health:" && curl -sf http://127.0.0.1:$FLASK_RUN_PORT && echo '\nFeed Generator running' || echo '\nFeed Generator down'
            }

            start-db-bg() {
              # Set a hard/soft virtual memory limit of 10GB (values in KB) for the active shell session
              # ulimit -v 10485760
              (
                surreal start \
                  --user root --pass surrealroot \
                  --bind 127.0.0.1:8000 \
                  "rocksdb://''${SURREAL_DATA_DIR:-/tmp/surreal-feed-dev}" \
                  > "''${SURREAL_DATA_DIR:-/tmp/surreal-feed-dev}.log" 2>&1 &
              )
              for i in {1..30}; do
                if curl -sf http://127.0.0.1:8000/health >/dev/null 2>&1; then
                  echo "SurrealDB is up at ws://127.0.0.1:8000"
                  return 0
                fi
                sleep 0.2
              done
              echo "SurrealDB did not become healthy in time"
              return 1
            }

            stop-db() {
              pkill -f "surreal start --user root --pass surrealroot" && \
                echo "SurrealDB stopped." || echo "SurrealDB was not running."
            }

            cat <<'EOF'
╔══════════════════════════════════════════════════════════════════════╗
║  Feed Generator Development Environment                              ║
╚══════════════════════════════════════════════════════════════════════╝

SURREAL_DATA_DIR = $SURREAL_DATA_DIR (default: /tmp/surreal-feed-dev)

Database commands:
  start-db     - Run SurrealDB in foreground (Ctrl+C to stop)
  start-db-bg  - Start SurrealDB in background
  stop-db      - Stop background SurrealDB
  check-db     - Check if SurrealDB is running
  run-query(path) - Run a SurrealQL query from a file

Indexer (Rust):
  cd indexer
  cargo run -- --db "ws://$SURREAL_BIND" \
  --username $SURREAL_USER --password $SURREAL_PASS -c /etc/ssl/certs/ca-bundle.crt -v
  check-indexer

Feed Generator (Python):
  cd feed-generator
  uv run --server -m server
  # or
  uv run --server python -m server

to format surrealdb files use:
  surqlfmt --write filename
EOF
          '';
        };
      }
    );
}