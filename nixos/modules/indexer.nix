{ config, lib, pkgs, rustToolchain, ... }:

with lib;

let
  cfg = config.services.indexer-feed;
  rustPlatform = pkgs.makeRustPlatform {
    cargo = rustToolchain;
    rustc = rustToolchain;
  };

  # Build the indexer from the source directory.
  #
  # Build caveats:
  #   - The indexer's Cargo.lock is .gitignored in the repo, so we let cargo
  #     regenerate it at build time and allow fetching the rsky-pds git dep
  #     with the builtin fetchGit (network access during the build).
  #   - The indexer's CLI args use -u/--username and -p/--password (see
  #     indexer/src/config.rs). For secrets we pass "$(cat $file)" so the
  #     password never lands in the Nix store or in `systemctl show`.
  indexerPackage = rustPlatform.buildRustPackage {
    name = "indexer-feed";
    # Filter the source at this boundary so changes elsewhere in the local
    # path flake (Python, Nix modules, docs) do not change the indexer's
    # derivation and trigger a full Rust rebuild.
    src = lib.cleanSource ../../indexer;

    # The indexer's Cargo.lock is .gitignored upstream (see indexer/.gitignore),
    # so it is NOT part of the staged source the path-flake input exposes and
    # buildRustPackage can't find one to vendor deps from. Re-generating it
    # inside the build is not possible either: the rsky-pds git dependency in
    # Cargo.toml needs network at lock-resolution time, and nix builds are
    # sandboxed. So we generate Cargo.lock once locally (`cargo
    # generate-lockfile` in the flake devShell) and vendor the result next to
    # this module. Regenerate whenever Cargo.toml changes:
    #   nix develop /home/paul/feed-generator# \
    #     --command bash -c 'cd indexer && cargo generate-lockfile \
    #                         && cp Cargo.lock ../nixos/modules/indexer-Cargo.lock'
    cargoLock.lockFile = ./indexer-Cargo.lock;
    cargoLock.allowBuiltinFetchGit = true;

    nativeBuildInputs = with pkgs; [
      pkg-config
      clang
      openssl
      # cargo-vendor-filterable + the builtin fetchGit mechanism: when
      # cargoHash is set (no Cargo.lock present at eval time),
      # buildRustPackage runs `cargo generate-lockfile` itself and fetches
      # deps into a fixed-output derivation. The git dep (rsky-pds) resolves
      # via the same fetchGit path -- no extra config needed for it.
    ];

    buildInputs = with pkgs; [
      openssl
      libgcc
    ];

    LIBCLANG_PATH = "${pkgs.libclang.lib}/lib";
    RUST_SRC_PATH = "${rustToolchain}/lib/rustlib/src/rust/library";
    LD_LIBRARY_PATH = lib.makeLibraryPath [
      pkgs.libgcc.lib
      pkgs.openssl
    ];

    # The indexer doesn't have standard tests, skip them
    doCheck = false;

    # Fix hardcoded paths for certificates
    postPatch = ''
      # The indexer defaults to /etc/ssl/certs/ISRG_Root_X1.pem
      # On NixOS, we patch to use the system bundle
      substituteInPlace src/config.rs \
        --replace '/etc/ssl/certs/ISRG_Root_X1.pem' '/etc/ssl/certs/ca-bundle.crt'
    '';
  };

  # Build command line arguments.
  #
  # For credentials we honour *File options first (sops-nix secret paths);
  # the inline cfg.password/cfg.username remain available for dev boxes.
  # When a *File is set the value is "$(cat /run/secrets/...)" so the secret
  # stays out of the Nix store and out of the systemd manager dump.
  usernameArg = if cfg.usernameFile != null
    then "\"$(cat ${cfg.usernameFile})\""
    else "\"${cfg.username}\"";
  passwordArg = if cfg.passwordFile != null
    then "\"$(cat ${cfg.passwordFile})\""
    else "\"${cfg.password}\"";

  args = concatStringsSep " " (flatten [
    (optional (cfg.db != "") "--db ${cfg.db}")
    (optional true "--username ${usernameArg}")
    (optional true "--password ${passwordArg}")
    (optional (cfg.mode != "") "--mode ${cfg.mode}")
    (optional (cfg.certificate != "") "--certificate ${cfg.certificate}")
    (optional (cfg.workerThreads != null) "--worker-threads ${toString cfg.workerThreads}")
    (optional (cfg.maxTasks != null) "--max-tasks ${toString cfg.maxTasks}")
    (optional (cfg.verbosity > 0) (concatStringsSep "" (genList (i: "-v") cfg.verbosity)))
  ]);

in
{
  options.services.indexer-feed = {
    enable = mkEnableOption "Bluesky indexer for feed generator";

    # Optionally allow using a pre-built binary instead of building from source
    package = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = ''
        Path to a pre-built indexer binary. If null, the indexer will be
        built from source. Useful for development or faster rebuilds.
      '';
    };

    db = mkOption {
      type = types.str;
      default = "ws://127.0.0.1:8000";
      description = "Database endpoint (including protocol and port)";
    };

    username = mkOption {
      type = types.str;
      default = "root";
      description = ''
        Inline database username. Ignored when usernameFile is set.
      '';
    };

    usernameFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = ''
        Path to a file (e.g. a sops-nix secret) whose first line is the
        database username. Takes precedence over `username`. Use this in
        production instead of baking the username into the Nix store.
      '';
    };

    password = mkOption {
      type = types.str;
      default = "";
      description = ''
        Inline database password. Ignored when passwordFile is set.
      '';
    };

    passwordFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = ''
        Path to a file (e.g. a sops-nix secret) whose first line is the
        database password. Takes precedence over `password`. Use this in
        production instead of baking the password into the Nix store.
      '';
    };

    mode = mkOption {
      type = types.enum [ "jetstream" "full" ];
      default = "jetstream";
      description = ''
        Indexer mode:
        - "jetstream": Only index from Jetstream (default, faster)
        - "full": Full repository indexing (slower, more comprehensive)
      '';
    };

    certificate = mkOption {
      type = types.str;
      default = "/etc/ssl/certs/ca-bundle.crt";
      description = "Path to SSL certificate for Jetstream connection";
    };

    workerThreads = mkOption {
      type = types.nullOr types.int;
      default = null;
      description = "Override tokio threadpool size (null = CPU count)";
    };

    maxTasks = mkOption {
      type = types.nullOr types.int;
      # IMPORTANT: do NOT default to null on production hosts. When null,
      # the indexer falls back to `num_cpus::get() * 50` background tasks,
      # which on an 8-core box = 400 concurrent repo backfills. Each one
      # downloads a full content-addressed CAR blob from a PDS and fires one
      # SurrealDB RPC per record, with no write batching. 400 of those
      # simultaneously exhaust memory (~5.7GiB observed) and fill the
      # SurrealDB listen backlog so /health probes time out -> downstream
      # feed-generator saw Funnel 502s. 8 keeps the historical backfill
      # well-mannered while still saturating the single DB writer.
      default = 8;
      description = ''
        Override parallel task count for full repo indexing. Defaults to 8
        (safe on a host that also runs SurrealDB and the feed server). Set
        higher only on a dedicated indexing box with a tuned database.
        Leaving this at the previous default of null makes the indexer use
        num_cpus::get() * 50, which has been observed to wedge SurrealDB.
      '';
    };

    verbosity = mkOption {
      type = types.int;
      default = 1;
      description = "Verbosity level: 0=warn, 1=info, 2=debug, 3+=trace";
    };

    # Dependencies on other services
    surrealdbHost = mkOption {
      type = types.str;
      default = "127.0.0.1";
      description = "SurrealDB host for dependency tracking";
    };

    surrealdbPort = mkOption {
      type = types.port;
      default = 8000;
      description = "SurrealDB port for dependency tracking";
    };
  };

  config = mkIf cfg.enable {
    systemd.services.indexer-feed = {
      description = "Bluesky indexer for feed generator";
      after = [
        "network.target"
        "surrealdb-feed.service"
      ];
      requires = [ "surrealdb-feed.service" ];
      wantedBy = [ "multi-user.target" ];

      path = with pkgs; [ coreutils curl ];
      environment = {
        LIBCLANG_PATH = "${pkgs.libclang.lib}/lib";
        RUST_SRC_PATH = "${rustToolchain}/lib/rustlib/src/rust/library";
        LD_LIBRARY_PATH = lib.makeLibraryPath [
          pkgs.libgcc.lib
          pkgs.openssl
        ];
      };

      preStart = ''
        # Wait for SurrealDB to be healthy
        echo "Waiting for SurrealDB at ${cfg.surrealdbHost}:${toString cfg.surrealdbPort}..."
        for i in {1..60}; do
          if curl -sf http://${cfg.surrealdbHost}:${toString cfg.surrealdbPort}/health >/dev/null 2>&1; then
            echo "SurrealDB is ready"
            exit 0
          fi
          sleep 2
        done
        echo "SurrealDB did not become healthy in time"
        exit 1
      '';

      # Use a shell wrapper so "$(cat $secretFile)" in ${args} is interpreted
      # at service start time. systemd parses ExecStart via /bin/sh when the
      # line starts with a shell builtin-free command but does NOT do command
      # substitution itself, so we explicitly run under bash.
      serviceConfig = {
        ExecStart = pkgs.writeShellScript "indexer-feed-start" ''
          exec ${if cfg.package != null then cfg.package else indexerPackage}/bin/indexer ${args}
        '';
        DynamicUser = true;
        Restart = "on-failure";
        RestartSec = "10s";
        # Defense-in-depth against a runaway full-mode backfill: cap the
        # indexer's resident set so the kernel OOM-killer hits the indexer
        # (and SurrealDB's writer queue drains) instead of letting it grow
        # until it starves the co-located surrealdb-feed process. 2GiB is
        # generous for jetstream (~60MiB steady) and tight enough that a
        # wedge is stopped before /health stops answering.
        MemoryMax = "2G";
        MemoryHigh = "1500M";
        # No special capabilities needed for the indexer
        CapabilityBoundingSet = "";
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectHome = true;
        ProtectClock = true;
        ProtectProc = "noaccess";
        ProcSubset = "pid";
        ProtectKernelLogs = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        ProtectControlGroups = true;
        ProtectHostname = true;
        RestrictSUIDSGID = true;
        RestrictRealtime = true;
        RestrictNamespaces = true;
        LockPersonality = true;
        RemoveIPC = true;
        SystemCallFilter = [
          "@system-service"
          "~@privileged"
        ];
      };
    };
  };
}