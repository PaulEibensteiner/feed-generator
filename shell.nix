# Compatibility shim: re-export the flake's default devShell for legacy
# `nix-shell` callers, in particular the `arrterian.nix-env-selector`
# VS Code extension (which as of 2026 does not natively support flakes).
#
# Usage in VS Code with nix-env-selector: pick this file as the environment.
# Otherwise prefer `nix develop` directly.
#
# `flake-compat` lets a non-flake Nix file consume flake outputs. We pin the
# nixpkgs revision used for the loader to the same one as flake.lock so the
# resulting environment is byte-identical to `nix develop`.
let
  flakeLock = builtins.fromJSON (builtins.readFile ./flake.lock);
  nixpkgsRev = flakeLock.nodes.nixpkgs.locked.rev;
  nixpkgsHash = flakeLock.nodes.nixpkgs.locked.narHash;

  pkgs = import
    (fetchTarball {
      url = "https://github.com/NixOS/nixpkgs/archive/${nixpkgsRev}.tar.gz";
      sha256 = nixpkgsHash;
    })
    { };

  # flake-compat: small library that exposes a flake's outputs to legacy nix-shell.
  flake-compat = pkgs.fetchzip {
    url = "https://github.com/edolstra/flake-compat/archive/refs/tags/v1.1.0.tar.gz";
    # Hash computed by: nix-prefetch-url --unpack --type sha256 <url>
    sha256 = "19d2z6xsvpxm184m41qrpi1bplilwipgnzv9jy17fgw421785q1m";
  };

  # Load this directory as a flake and extract the default devShell for this system.
  devShell =
    (import flake-compat { src = ./.; }).shellNix.devShells.${builtins.currentSystem}.default;
in
devShell
