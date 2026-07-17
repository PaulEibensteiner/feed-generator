# SurrealDB powered Feed Generator Server

## Architecture

The system consists of three services:

1. **SurrealDB** (`nixos/modules/surrealdb.nix`) - Database backend
2. **Indexer** (`nixos/modules/indexer.nix`) - Rust-based Bluesky network indexer
3. **Feed Generator** (`nixos/modules/feed-generator.nix`) - Python/Flask feed API server

## 🚀 Quick Start: Local Development on NixOS

**Enter the development shell at the project root:**

this is automatically done when using the nix environment

```bash
cd /home/paul/feed-generator
nix develop
```

This gives you:
- Rust toolchain (via fenix)
- Python 3.11 + uv
- SurrealDB binary
- All system dependencies
- NPM and the [surreal formatter](https://surrealdb.com/docs/reference/cli/formatter/overview)

**Start/Stop SurrealDB in Background**

```
start-db-bg
stop-db
```

**Build and run Indexer**

```
cargo run -- --db "ws://$SURREAL_BIND" \
  --username $SURREAL_USER --password $SURREAL_PASS -c /etc/ssl/certs/ca-bundle.crt -v
```

or (takes forever):

```
cd indexer
cargo build --release
./target/release/indexer --db "ws://SURREAL_BIND" \
  --username $SURREAL_USER --password $SURREAL_PASS -v
```

**Run feed Generator**

```
sudo tailscale funnel reset
sudo tailscale serve reset
sudo tailscale funnel --bg $FLASK_RUN_PORT
cd feed-generator
uv run flask run
```



### Production Deployment on NixOS

The project provides NixOS modules that:
- Build all services from source
- Configure systemd services with proper dependencies
- Include security hardening
- Support automatic restarts

Add to your `/etc/nixos/flake.nix`:

```nix
inputs = {
  nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  feed-generator.url = "path:/home/paul/feed-generator";
};

outputs = { self, nixpkgs, feed-generator, ... }: {
  nixosConfigurations.my-server = nixpkgs.lib.nixosSystem {
    system = "x86_64-linux";
    modules = [
      feed-generator.nixosModules.default
      ({ config, ... }: {
        services.feed-generator.enable = true;
        services.surrealdb-feed.pass = "your_strong_password";
        services.feed-generator.workers = 4;
      })
    ];
  };
};
```

Then rebuild: `sudo nixos-rebuild switch --flake /etc/nixos#my-server`

See [NIXOS_DEPLOYMENT.md](NIXOS_DEPLOYMENT.md) for complete documentation.
