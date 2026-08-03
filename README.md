# SurrealDB powered Feed Generator Server

## Why am I not running this feed for myself and friends?

- Bluesky is a privacy nightmare. Every like, comment, post etc. is broadcast publicly.
- Any really interesting feed algorithm (using text / image embeddings for two tower models, or fuzzy logic NNs) would take up big amounts of compute just to embed pre-selected posts. I don't want to pay for a dedicated machine just for this side project.
- Even just monitoring the firehose and saving it up to a few weeks takes up a few hundres of GB. With current disk prices something I also don't want to pay for.

## Architecture

The system consists of three services:

1. **SurrealDB** (`nixos/modules/surrealdb.nix`) - Database backend
2. **Indexer** (`nixos/modules/indexer.nix`) - Rust-based Bluesky network indexer
3. **Feed Generator** (`nixos/modules/feed-generator.nix`) - Python/Flask feed API server

## 🚀 Quick Start: Local Development on NixOS

**Enter the development shell at the project root:**

```bash
cd /path/to/feed-generator
nix develop
```

This gives you:
- Rust toolchain (via fenix)
- Python 3.11 + uv
- SurrealDB binary
- All system dependencies
- NPM and the [surreal formatter](https://surrealdb.com/docs/reference/cli/formatter/overview)

**Run the components**

see folder `scripts` or vscode tasks.

### Using direnv

The repository includes a `.envrc` that combines the Nix development shell
with the project `.env` file:

```bash
use flake
dotenv .env
```

Install `direnv`, then allow the repository once:

```bash
direnv allow
```

After that, entering the repository loads the flake development environment
and exports values such as `HOSTNAME`, `HANDLE`, `RECORD_NAME`, and the
publishing credentials from `.env`. Run `direnv reload` after changing `.env`.

Keep `.env` private. It is intended for interactive development and running
`publish_feed.py`; it is not the source of configuration for the production
systemd services.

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
  feed-generator.url = "path:/path/to/feed-generator";
};

outputs = { self, nixpkgs, feed-generator, ... }: {
  nixosConfigurations.my-server = nixpkgs.lib.nixosSystem {
    system = "x86_64-linux";
    modules = [
      feed-generator.nixosModules.surrealdb-feed
      feed-generator.nixosModules.indexer-feed
      feed-generator.nixosModules.feed-generator
      ({ config, ... }: {
        services.feed-generator = {
          enable = true;
          hostname = "feed.example.com";
          surrealFeedAuthorDid = "did:plc:...";
          surrealdbUserFile = config.sops.secrets.surrealdb_user.path;
          surrealdbPasswordFile = config.sops.secrets.surrealdb_password.path;
          workers = 4;
        };

        services.surrealdb-feed = {
          enable = true;
          userFile = config.sops.secrets.surrealdb_user.path;
          passFile = config.sops.secrets.surrealdb_password.path;
        };
      })
    ];
  };
};
```

Then rebuild: `sudo nixos-rebuild switch --flake /etc/nixos#my-server`

See [NIXOS_DEPLOYMENT.md](NIXOS_DEPLOYMENT.md) for complete documentation.
