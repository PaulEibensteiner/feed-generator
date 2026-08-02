# Feed Generator - NixOS Deployment Guide

## 🌐 Production Deployment

### Option A: Import into Your Existing NixOS Config

Add the feed generator to your `/etc/nixos/flake.nix`:

```nix
{
  description = "My NixOS configuration";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    
    # Import feed generator from a local path
    feed-generator = {
      url = "path:/path/to/feed-generator";
    };
  };

  outputs = { self, nixpkgs, feed-generator, ... }: {
    nixosConfigurations.your-server = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        # Import the service modules
        feed-generator.nixosModules.surrealdb-feed
        feed-generator.nixosModules.indexer-feed
        feed-generator.nixosModules.feed-generator
        
        ({ config, ... }: {
          # Enable the services
          services.feed-generator.enable = true;
          
          # Override defaults
          services.surrealdb-feed.pass = "your_strong_password";
          services.feed-generator.workers = 4;
        })
      ];
    };
  };
}
```

Then rebuild:

```bash
sudo nixos-rebuild switch --flake /etc/nixos#your-server
```

## Interactive Environment with direnv

The repository `.envrc` contains:

```bash
use flake
dotenv .env
```

This is for interactive work only. `use flake` enters the Nix development
shell, and `dotenv .env` exports variables used by `publish_feed.py` and local
development commands.

From the repository root:

```bash
direnv allow
direnv reload
```

Do not use `.envrc` or `.env` as the production service configuration.
Systemd services do not inherit your interactive shell environment. Configure
the production hostname, author DID, and service options in NixOS, and provide
SurrealDB credentials through `surrealdbUserFile` and
`surrealdbPasswordFile` backed by `sops-nix`.

## 🔧 Configuration Reference

### SurrealDB (`services.surrealdb-feed`)

```nix
services.surrealdb-feed = {
  enable = true;
  package = pkgs.surrealdb;        # Package to use
  dbPath = "rocksdb:///var/lib/surrealdb-feed/";  # Storage path
  host = "127.0.0.1";              # Bind address
  port = 8000;                     # Port
  user = "root";                   # Username
  pass = "surrealroot";            # ⚠️ CHANGE IN PRODUCTION!
  openFirewall = false;            # Open port in firewall
};
```

### Indexer (`services.indexer-feed`)

```nix
services.indexer-feed = {
  enable = true;
  package = null;                  # null = build from source
  db = "ws://127.0.0.1:8000";      # Database endpoint
  username = "root";
  password = "surrealroot";
  mode = "jetstream";              # "jetstream" or "full"
  certificate = "/etc/ssl/certs/ca-bundle.crt";
  workerThreads = null;            # null = CPU count
  maxTasks = null;                 # null = CPU count * 32
  verbosity = 1;                   # 0=warn, 1=info, 2=debug, 3+=trace
};
```

### Feed Generator (`services.feed-generator`)

```nix
services.feed-generator = {
  enable = true;
  package = null;                  # null = build from source
  host = "127.0.0.1";              # Funnel/reverse proxy target
  port = 8080;                     # Port
  hostname = "feed.example.com";  # Public HTTPS hostname
  surrealFeedAuthorDid = "did:plc:...";
  surrealdbHost = "127.0.0.1";
  surrealdbPort = 8000;
  surrealdbUserFile = config.sops.secrets.surrealdb_user.path;
  surrealdbPasswordFile = config.sops.secrets.surrealdb_password.path;
  workers = 1;                     # Gunicorn workers (increase for production)
  logLevel = "info";               # debug, info, warning, error, critical
  openFirewall = false;            # Funnel does not require a public port
};
```

## 📦 Service Management

### Check Status

```bash
sudo systemctl status surrealdb-feed
sudo systemctl status indexer-feed
sudo systemctl status feed-generator
```

### View Logs

```bash
sudo journalctl -u surrealdb-feed -f
sudo journalctl -u indexer-feed -f
sudo journalctl -u feed-generator -f
```

### Restart Services

```bash
sudo systemctl restart indexer-feed
sudo systemctl restart feed-generator
```

### Enable/Disable

```bash
sudo systemctl enable --now feed-generator  # Enable and start
sudo systemctl disable feed-generator      # Disable (stops on next boot)
```

## 🔐 Security Considerations

1. **Change the default password** - Set a strong `services.surrealdb-feed.pass`
2. **Keep SurrealDB local** - Default `host = "127.0.0.1"` and `openFirewall = false` is good
3. **Use HTTPS** - Put Nginx/Caddy in front of the feed generator for production
4. **Firewall** - Only open port 8080 to the world if you need external access
5. **Dynamic users** - All services run as unprivileged dynamic users

## 🐛 Troubleshooting

### SurrealDB not starting

```bash
sudo journalctl -u surrealdb-feed -n 50
```

Check if port 8000 is already in use.

### Indexer can't connect

- Verify SurrealDB is running: `curl http://127.0.0.1:8000/health`
- Check credentials match between services
- Review indexer logs: `sudo journalctl -u indexer-feed -f`

### Build failures

For development builds, use `nix develop` to get all dependencies:

```bash
cd /path/to/feed-generator
nix develop
cd indexer && cargo build --release
```

### Version mismatch errors

The indexer's Rust crate version must match the SurrealDB server version.

```bash
surreal version  # Check server version
grep "surrealdb =" indexer/Cargo.toml  # Check client version
```

If they're on different major versions, pin the package:

```nix
services.surrealdb-feed.package = pkgs.surrealdb_2_6;  # Example
```

## 🔄 Migration from Docker

If you're migrating from the Docker Compose setup:

1. Stop Docker services:
   ```bash
   docker compose -f docker-compose.surreal.yml down
   ```

2. Data migration (optional - you can also start fresh):
   ```bash
   sudo cp -r ./surreal_data /var/lib/surrealdb-feed/
   sudo chown -R surrealdb-feed:surrealdb-feed /var/lib/surrealdb-feed
   ```

3. Follow the production deployment steps above.

## 📚 Additional Resources

- [NixOS Module System](https://nixos.org/manual/nixos/stable/#sec-writing-modules)
- [Systemd Service Configuration](https://www.freedesktop.org/software/systemd/man/systemd.service.html)
- [SurrealDB Documentation](https://surrealdb.com/docs)
- [AT Protocol Feed Spec](https://atproto.com/specs/feed-generators)