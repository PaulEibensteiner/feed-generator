{
  description = "Bluesky Feed Generator - NixOS modules and development environment";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
    fenix = {
      url = "github:nix-community/fenix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    pyproject-nix = {
      url = "github:pyproject-nix/pyproject.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    uv2nix = {
      url = "github:pyproject-nix/uv2nix";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.pyproject-nix.follows = "pyproject-nix";
    };
    pyproject-build-systems = {
      url = "github:pyproject-nix/build-system-pkgs";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.pyproject-nix.follows = "pyproject-nix";
      inputs.uv2nix.follows = "uv2nix";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      flake-utils,
      fenix,
      pyproject-nix,
      uv2nix,
      pyproject-build-systems,
    }:
    {
      # NixOS modules that can be imported in your /etc/nixos/flake.nix
      nixosModules = {
        surrealdb-feed = import ./nixos/modules/surrealdb.nix;
        indexer-feed = { pkgs, ... }@moduleArgs:
          import ./nixos/modules/indexer.nix (moduleArgs // {
            rustToolchain = fenix.packages.${pkgs.stdenv.hostPlatform.system}.stable.toolchain;
          });
        feed-generator = import ./nixos/modules/feed-generator.nix {
          inherit pyproject-nix uv2nix pyproject-build-systems;
        };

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

        # Base Python environment for the development shell; project
        # dependencies are resolved by uv2nix from uv.lock.
        pythonEnv = pkgs.python312.withPackages (
          ps: with ps; [
            setuptools
            pip
          ]
        );

        feedWorkspace = uv2nix.lib.workspace.loadWorkspace {
          workspaceRoot = ./feed-generator;
        };
        feedPythonSet =
          (pkgs.callPackage pyproject-nix.build.packages {
            python = pkgs.python311;
          }).overrideScope (
            nixpkgs.lib.composeManyExtensions [
              pyproject-build-systems.overlays.wheel
              (feedWorkspace.mkPyprojectOverlay { sourcePreference = "wheel"; })
              (final: prev: {
                peewee = prev.peewee.overrideAttrs (old: {
                  nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ final.resolveBuildSystem {
                    setuptools = [ ];
                  };
                });
              })
            ]
          );
        feedGeneratorEnv = feedPythonSet.mkVirtualEnv "feed-generator-env" feedWorkspace.deps.default;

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
            version = "3.2.0";
          in
          pkgs.stdenv.mkDerivation {
            pname = "surrealdb";
            inherit version;
            # Note: filename has 'v' prefix in front of version (surreal-v3.2.0...)
            src = pkgs.fetchurl {
              url = "https://github.com/surrealdb/surrealdb/releases/download/v${version}/surreal-v${version}.linux-amd64.tgz";
              # sha256 published on the v3.2.0 GitHub release page
              sha256 = "sha256:9c0a9ae29444f3b144a1261fc923116b0e10a3cbadc478cabc9009b3beb9bb3a";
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
        packages.feed-generator = feedGeneratorEnv;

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

            # Python and uv for local development and dependency management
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

          # shell hooks are printed by direnv only on first evaluation
          # so you'll never see it in vscode apparently
          shellHook = ''
            # Create a local directory for global npm installations
            # NOTE: the package is @surrealdb/surql-fmt, but it ships the
            # binary as `surqlfmt` (no dash). Don't rename here or the
            # `command -v` check will always fail and re-install needlessly.
            export NPM_CONFIG_PREFIX="$PWD/.npm-global"
            export PATH="$PWD/.npm-global/bin:$PATH"

            # Automatically install surqlfmt if missing
            if ! command -v surqlfmt &> /dev/null; then
              echo "Installing @surrealdb/surql-fmt (provides binary `surqlfmt`)..."
              npm install -g @surrealdb/surql-fmt
            fi

            echo "SurrealDB formatting environment loaded!"
            echo "npm version: $(npm --version)"
            echo "surqlfmt version: $(surqlfmt --version)"
          '';
        };
      }
    );
}