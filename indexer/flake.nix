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
            version = "3.2.0";
          in
          pkgs.stdenv.mkDerivation {
            pname = "surrealdb";
            inherit version;
            src = pkgs.fetchurl {
              url = "https://github.com/surrealdb/surrealdb/releases/download/v${version}/surreal-v${version}.linux-amd64.tgz";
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
        };

        formatter = pkgs.nixfmt-rfc-style;
      }
    );
}
