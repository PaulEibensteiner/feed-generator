{
  pyproject-build-systems,
  pyproject-nix,
  uv2nix,
}:
{ config, lib, pkgs, ... }:

with lib;

let
  cfg = config.services.feed-generator;

  pythonForProject = pkgs.python311;
  feedGeneratorSrc = ../../feed-generator;

  workspace = uv2nix.lib.workspace.loadWorkspace {
    workspaceRoot = feedGeneratorSrc;
  };
  pythonSet =
    (pkgs.callPackage pyproject-nix.build.packages {
      python = pythonForProject;
    }).overrideScope (
      lib.composeManyExtensions [
        pyproject-build-systems.overlays.wheel
        (workspace.mkPyprojectOverlay { sourcePreference = "wheel"; })
        (final: prev: {
          peewee = prev.peewee.overrideAttrs (old: {
            nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ final.resolveBuildSystem {
              setuptools = [ ];
            };
          });
        })
      ]
    );
  feedGeneratorPackage = pythonSet.mkVirtualEnv "feed-generator-env" workspace.deps.default;

in
{
  options.services.feed-generator = {
    enable = mkEnableOption "Bluesky feed generator server";

    package = mkOption {
      type = types.nullOr types.package;
      default = null;
      description = ''
        Custom package for the feed generator. If null, the feed generator
        will be built from the source directory.
      '';
    };

    host = mkOption {
      type = types.str;
      default = "127.0.0.1";
      description = "The host that the feed generator server will bind to";
    };

    port = mkOption {
      type = types.port;
      default = 8080;
      description = "The port that the feed generator server will bind to";
    };

    # --- SurrealDB connection (consumed by server/config.py) ----------------
    surrealdbHost = mkOption {
      type = types.str;
      default = "127.0.0.1";
      description = "SurrealDB host";
    };

    surrealdbPort = mkOption {
      type = types.port;
      default = 8000;
      description = "SurrealDB port";
    };

    surrealdbUser = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = ''
        Inline SurrealDB username. Ignored when surrealdbUserFile is set.
      '';
    };

    surrealdbUserFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = ''
        Path to a file (e.g. a sops-nix secret) whose first line is the
        SurrealDB username. Takes precedence over `surrealdbUser`.
      '';
    };

    surrealdbPassword = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = ''
        Inline SurrealDB password. Ignored when surrealdbPasswordFile is set.
      '';
    };

    surrealdbPasswordFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = ''
        Path to a file (e.g. a sops-nix secret) whose first line is the
        SurrealDB password. Takes precedence over `surrealdbPassword`.
      '';
    };

    # --- ATProto / did:web identity -----------------------------------------
    # server/config.py requires HOSTNAME (raises RuntimeError otherwise) and
    # builds SERVICE_DID = did:web:<HOSTNAME> when SERVICE_DID is unset.
    hostname = mkOption {
      type = types.str;
      description = ''
        Public hostname of the feed generator. Used for did:web identity
        (config.SERVICE_DID defaults to did:web:<hostname>). Must be set;
        server/config.py raises RuntimeError when HOSTNAME is empty.
      '';
    };

    serviceDid = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = ''
        Optional explicit service DID. When null, defaults to
        did:web:<hostname>.
      '';
    };

    surrealFeedAuthorDid = mkOption {
      type = types.str;
      description = ''
        DID that publishes the SurrealDB-backed feed records. This is
        exported as SURREAL_FEED_AUTHOR_DID and is independent of hostname.
      '';
    };

    authorizedUserDids = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = ''
        DIDs allowed to use authenticated feed endpoints. Exported as the
        comma-separated AUTHORIZED_USER_DIDS value; an empty list denies all.
      '';
    };

    # --- SurrealQL-backed feeds ---------------------------------------------
    enableSurrealFeeds = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Whether to enable the SurrealQL-backed feed algos (SURREAL_FEEDS=true).
        Disable if you only want the legacy SQLite algos.
      '';
    };

    surrealNamespace = mkOption {
      type = types.str;
      default = "atp";
      description = "SurrealDB namespace for feed storage";
    };

    surrealDatabase = mkOption {
      type = types.str;
      default = "atp";
      description = "SurrealDB database name for feed storage";
    };

    openFirewall = mkOption {
      type = types.bool;
      default = false;
      description = "Open the feed generator port in the firewall";
    };

    workers = mkOption {
      type = types.int;
      default = 1;
      description = "Number of gunicorn worker processes";
    };

    logLevel = mkOption {
      type = types.enum [ "debug" "info" "warning" "error" "critical" ];
      default = "info";
      description = "Log level for gunicorn / the feed generator";
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.surrealdbUser != null || cfg.surrealdbUserFile != null;
        message = "services.feed-generator requires surrealdbUser or surrealdbUserFile.";
      }
      {
        assertion = cfg.surrealdbPassword != null || cfg.surrealdbPasswordFile != null;
        message = "services.feed-generator requires surrealdbPassword or surrealdbPasswordFile.";
      }
    ];

    systemd.services.feed-generator = {
      description = "Bluesky feed generator server";
      # The feed server only HARD-requires SurrealDB: if SurrealDB dies the
      # server has nothing to query. It USED to also `Requires=indexer-feed`,
      # but an indexer restart/OOM/backfill stall must NOT take the live
      # feed offline (Funnel 502 / did:web failures), so that hard dep was
      # moved to `wants` (soft dependency). `after` is kept so we still get
      # clean boot ordering when both units are enabled.
      after = [
        "network.target"
        "surrealdb-feed.service"
        "indexer-feed.service"
      ];
      requires = [ "surrealdb-feed.service" ];
      wants = [ "indexer-feed.service" ];
      wantedBy = [ "multi-user.target" ];

      # Query model defaults validate their bundled SurrealQL with the
      # `surreal validate` CLI at first request.
      path = with pkgs; [ coreutils curl config.services.surrealdb-feed.package ];

      environment = {
        # --- Variables consumed directly by server/config.py ----------------
        # HOSTNAME is REQUIRED -- config.py raises RuntimeError without it.
        HOSTNAME = cfg.hostname;
        SERVICE_DID = mkIf (cfg.serviceDid != null) cfg.serviceDid;
        SURREAL_FEED_AUTHOR_DID = cfg.surrealFeedAuthorDid;
        AUTHORIZED_USER_DIDS = concatStringsSep "," cfg.authorizedUserDids;
        # SURREAL_FEEDS toggles the SurrealQL-backed feed algos.
        SURREAL_FEEDS = if cfg.enableSurrealFeeds then "true" else "false";
        SURREAL_URL = "ws://${cfg.surrealdbHost}:${toString cfg.surrealdbPort}/rpc";
        SURREAL_NS = cfg.surrealNamespace;
        SURREAL_DB = cfg.surrealDatabase;
        # server.database is imported by the data stream even when all
        # configured feeds use SurrealDB, so keep its SQLite state on the
        # writable service dataset rather than in the Nix store working dir.
        FEED_DATABASE_PATH = "/var/lib/surrealdb-feed/feed_database.db";
        # Username/password: when using *File variants we export *_FILE so a
        # tiny preStart writes the actual value into a tmpfile the app reads,
        # OR (simpler) the ExecStart wrapper cats them into the env. We use
        # the latter to avoid leaving plaintext in /proc/<pid>/environ of the
        # gunicorn master -- but module consumers who prefer the inline
        # option still work without a wrapper script.
        SURREAL_USER = mkIf (cfg.surrealdbUserFile == null) cfg.surrealdbUser;
        # SURREAL_PASS is set dynamically below via the envfile/preStart path
        # when surrealdbPasswordFile is set; otherwise inline.
        SURREAL_PASS = mkIf (cfg.surrealdbPasswordFile == null) cfg.surrealdbPassword;
      };

      preStart = ''
        # Wait for SurrealDB to be healthy (5xx here would crash the server
        # at import time when it tries to sign in).
        echo "Waiting for SurrealDB at ${cfg.surrealdbHost}:${toString cfg.surrealdbPort}..."
        for i in {1..60}; do
          if curl -sf http://${cfg.surrealdbHost}:${toString cfg.surrealdbPort}/health >/dev/null 2>&1; then
            echo "SurrealDB is ready"
            break
          fi
          sleep 2
        done
      '';

      serviceConfig = let
        pythonPackage = if cfg.package != null then cfg.package else feedGeneratorPackage;
        # When a password/username *File is given, the secret is loaded via
        # a generated env file under /run so it never appears in the unit's
        # Environment= lines. Otherwise we fall back to the inline value.
        envFileNeeded = cfg.surrealdbPasswordFile != null || cfg.surrealdbUserFile != null;
        envFile = pkgs.writeShellScriptBin "feed-generator-envfile" ''
          mkdir -p /run/feed-generator
          ${optionalString (cfg.surrealdbUserFile != null) ''
            printf 'SURREAL_USER=%s\n' "$(cat ${cfg.surrealdbUserFile})" > /run/feed-generator/secrets.env
          ''}
          ${optionalString (cfg.surrealdbPasswordFile != null) ''
            printf 'SURREAL_PASS=%s\n' "$(cat ${cfg.surrealdbPasswordFile})" >> /run/feed-generator/secrets.env
          ''}
          chmod 600 /run/feed-generator/secrets.env
        '';
      in {
        # Always use gunicorn (single workers too), because the project ships
        # no __main__ / app.run() entrypoint -- ``python -m server`` is a
        # no-op (server/__init__.py is empty).
        ExecStart = "${pythonPackage}/bin/gunicorn "
          + "--bind ${cfg.host}:${toString cfg.port} "
          + "--workers ${toString cfg.workers} "
          + "--access-logfile - --error-logfile - "
          + "--log-level ${cfg.logLevel} "
          + "'server.app:app'";
        ExecStartPre = mkIf envFileNeeded "${envFile}/bin/feed-generator-envfile";
        EnvironmentFile = mkIf envFileNeeded "-/run/feed-generator/secrets.env";

        WorkingDirectory = "${pythonPackage}";
        StateDirectory = "surrealdb-feed";

        DynamicUser = true;
        Restart = "on-failure";
        RestartSec = "10s";

        # Security hardening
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

    networking.firewall.allowedTCPPorts = mkIf cfg.openFirewall [ cfg.port ];
  };
}
