# SkyFeed Indexer

ATProto/Bluesky Indexer, powered by [SurrealDB](https://github.com/surrealdb/surrealdb) and [Jetstream](https://github.com/bluesky-social/jetstream), written in [Rust](https://www.rust-lang.org/).

> **Origin:** Copied as plain files from `docs/skyfeed-dev/indexer-rust/` (upstream:
> https://github.com/skyfeed-dev/indexer-rust). This copy lives inside the main feed-generator
> repository and is expected to be heavily edited locally. The pristine upstream reference
> is preserved under `docs/skyfeed-dev/indexer-rust/` and should NOT be edited in place —
> re-sync from upstream later via `git subtree`/`git remote` if needed.

The indexer attaches a websocket to a Jetstream endpoint and converts all received events to SurrealDB queries. Temporary outtages are handled by the cursor system, which allows the indexer to resume indexing from the last known event.

The database can then be used to run powerful queries on the network data or build advanced custom feeds. All skyfeed.xyz feeds are powered by this service.

## Installation

1. Install the latest stable rust compiler from [rustup.rs](https://rustup.rs/).
2. Install either onto your system or into a docker container a [SurrealDB](https://surrealdb.com/docs/surrealdb/installation/running).
3. Generate a secure password, which may be generated using `openssl rand -base64 32` or `pwgen -s 32 1`.
4. Launch SurrealDB with the following flags: `surreal start --user root --pass <password here> --bind 127.0.0.1:8000 <dbtype>:<dbfile>`.
5. Clone the repository and run `cargo build --release`.
6. Launch the indexer with `./target/release/indexer [--help]`.

## Installation on NixOS

I'll research the key facts before giving you a precise plan: the NixOS SurrealDB module situation, your indexer's required args, and the toolchain setup. 

Searched NixOS/nixpkgs for "path:nixos/modules/services/databases surrealdb", 1 result



Fetched https://github.com/NixOS/nixpkgs/blob/master/nixos/modules/services/databases/surrealdb.nix

Read [](file:///home/paul/feed-generator/indexer/src/config.rs)

Here's what you need to do, broken into the three parts that matter on NixOS.

### Part A — Replace Docker with the NixOS SurrealDB service

NixOS ships an official `services.surrealdb` module, so you don't need Docker at all. Add this block inside the `({ pkgs, pkgs-unstable, ... }:` module in flake.nix:

```nix
services.surrealdb = {
  enable = true;
  host = "127.0.0.1";          # matches docker bind 127.0.0.1:8000
  port = 8000;
  dbPath = "rocksdb:///var/lib/surrealdb/";
  extraFlags = [ "--user" "root" "--pass" "surrealroot" ];
  package = pkgs.surrealdb;    # see version note below
};
# open the port if anything connects from another machine (not needed for local)
networking.firewall.allowedTCPPorts = [ 8000 ];
```

Then apply: `sudo nixos-rebuild switch --flake /etc/nixos#nixos`

⚠️ **Version pinning** — your docker-compose.surreal.yml is pinned to `v2.6.5` because a major-version mismatch (server 3.x vs client 2.x in the indexer's Rust crate) breaks the WebSocket subprotocol handshake. The NixOS module defaults to `pkgs.surrealdb` from whatever your nixpkgs-unstable resolves to. After the switch, check `surreal version`. As long as it stays on the `2.x` line it will interop with the `2.6.5` client. If you hit *"Server sent no subprotocol"*, pin `services.surrealdb.package` to exactly 2.6.5 (overlay or build from source).

### Part B — Build the indexer with its flake

The indexer directory already has a `flake.nix` providing a fenix toolchain devShell. Use it rather than installing rust system-wide:

```bash
cd /home/paul/feed-generator/indexer
nix develop          # enters devShell with cargo, openssl, pkg-config, libclang
cargo build --release
exit
```

This produces `indexer/target/release/indexer`. (Your VS Code "build indexer" task — `cargo build --release` — works too once you're in the devShell.)

### Part C — Run the indexer

```bash
./indexer/target/release/indexer \
  --db ws://127.0.0.1:8000 --username root --password surrealroot -v
```

Or just run the existing **"start indexer"** task once the binary is built.

Notes:
- **Data is not migrated.** Docker's rocksdb lived in `./surreal_data`; the NixOS service starts fresh in `/var/lib/surrealdb` (owned by a dynamic service user). If you want a clean reindex, add `--mode full` (the `flake.nix` shellHook shows this pattern). To reuse old data you'd have to copy `surreal_data/` into `/var/lib/surrealdb/` under the service's UID, which is fiddly with `DynamicUser` — easier to reindex.
- **TLS certificate caveat.** The indexer defaults its cert to `/etc/ssl/certs/ISRG_Root_X1.pem` (Let's Encrypt root, used to verify the Jetstream WSS connection). NixOS does **not** lay out individual PEM files like that — the system bundle is ca-bundle.crt. If you get a TLS/handshake error against Jetstream at startup, add `-c /etc/ssl/certs/ca-bundle.crt`.

## Logging Levels

The indexer uses `-v` verbosity flags to control log level:

- no `-v`: `warn` (default)
- `-v`: `info`
- `-vv`: `debug`
- `-vvv` (or more): `trace`

Examples:

- warning only (default): `./target/release/indexer --db ws://127.0.0.1:8000 --username root --password <password>`
- include info logs: `./target/release/indexer --db ws://127.0.0.1:8000 --username root --password <password> -v`
- include debug logs: `./target/release/indexer --db ws://127.0.0.1:8000 --username root --password <password> -vv`
- include trace logs: `./target/release/indexer --db ws://127.0.0.1:8000 --username root --password <password> -vvv`
