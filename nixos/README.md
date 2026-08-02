# NixOS Modules

This directory contains NixOS modules for the feed generator services.

## Module Structure

### `surrealdb.nix`

Configures SurrealDB as a systemd service.

- **Service name:** `surrealdb-feed`
- **Default port:** 8000
- **Default user:** `root`
- **Default password:** `surrealroot` (⚠️ CHANGE IN PRODUCTION)

### `indexer.nix`

Builds and runs the Rust indexer as a systemd service.

- **Service name:** `indexer-feed`
- **Builds from:** `../indexer` (relative to this file)
- **Dependencies:** SurrealDB
- **Auto-restarts** on failure

### `feed-generator.nix`

Builds and runs the Python/Flask feed generator as a systemd service.

- **Service name:** `feed-generator`
- **Builds from:** `../feed-generator` (relative to this file)
- **Dependencies:** SurrealDB, Indexer
- **Auto-restarts** on failure
- **Supports Gunicorn** for production (multi-worker)

## Usage

### Importing Individual Modules

In your NixOS configuration:

```nix
{ config, lib, pkgs, ... }:
{
  imports = [
    ./nixos/modules/surrealdb.nix
    ./nixos/modules/indexer.nix
    ./nixos/modules/feed-generator.nix
  ];

  services.surrealdb-feed.enable = true;
  services.surrealdb-feed.pass = "strong_password";

  services.indexer-feed.enable = true;
  services.indexer-feed.password = "strong_password";

  services.feed-generator.enable = true;
  services.feed-generator.surrealdbPassword = "strong_password";
}
```

### Importing the Service Modules

The root `flake.nix` exports the three service modules individually:

```nix
imports = [
  (import /home/paul/feed-generator/flake.nix).nixosModules.surrealdb-feed
  (import /home/paul/feed-generator/flake.nix).nixosModules.indexer-feed
  (import /home/paul/feed-generator/flake.nix).nixosModules.feed-generator
];

services.feed-generator.enable = true;
```

## Module Options

Each module defines its own set of options under `services.<service-name>`.

See the module files for complete option documentation.

## Build Override

If you want to use pre-built binaries instead of building from source:

```nix
services.indexer-feed.package = /path/to/built/indexer;
services.feed-generator.package = /path/to/built/feed-generator;
```

This is useful for:
- Faster rebuilds during development
- CI/CD pipelines with external builds
- Testing specific binary versions