{ config, lib, pkgs, ... }:

with lib;

let
  cfg = config.services.indexer-feed;

  # Build the indexer from the source directory
  indexerPackage = pkgs.rustPlatform.buildRustPackage {
    name = "indexer-feed";
    src = ../indexer;

    # Use Cargo.lock from the indexer directory
    cargoLock.lockFile = ../indexer/Cargo.lock;

    nativeBuildInputs = with pkgs; [
      pkg-config
      clang
      openssl
    ];

    buildInputs = with pkgs; [
      openssl
      libgcc
    ];

    LIBCLANG_PATH = "${pkgs.libclang.lib}/lib";
    RUST_SRC_PATH = "${pkgs.rustPlatform.rustcSrc}/lib/rustlib/src/rust/library";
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

  # Build command line arguments
  args = concatStringsSep " " (flatten [
    (optional (cfg.db != "") "--db ${cfg.db}")
    (optional (cfg.username != "") "--username ${cfg.username}")
    (optional (cfg.password != "") "--password ${cfg.password}")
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
      description = "Database username";
    };

    password = mkOption {
      type = types.str;
      default = "";
      description = "Database password";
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
      default = null;
      description = "Override parallel task count for full repo indexing (null = CPU count * 32)";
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
      wants = [ "surrealdb-feed.service" ];
      wantedBy = [ "multi-user.target" ];

      path = with pkgs; [ coreutils curl ];
      environment = {
        LIBCLANG_PATH = "${pkgs.libclang.lib}/lib";
        RUST_SRC_PATH = "${pkgs.rustPlatform.rustcSrc}/lib/rustlib/src/rust/library";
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

      serviceConfig = {
        ExecStart = "${if cfg.package != null then cfg.package else indexerPackage}/bin/indexer ${args}";
        DynamicUser = true;
        Restart = "on-failure";
        RestartSec = "10s";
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