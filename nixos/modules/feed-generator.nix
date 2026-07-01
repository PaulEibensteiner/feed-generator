{ config, lib, pkgs, ... }:

with lib;

let
  cfg = config.services.feed-generator;

  # Build the Python feed generator from source
  feedGeneratorPackage = pkgs.python311.pkgs.buildPythonApplication {
    name = "feed-generator";
    src = ../feed-generator;

    # Propagate runtime dependencies
    propagatedBuildInputs = with pkgs.python311.pkgs; [
      atproto
      peewee
      flask
      python-dotenv
    ];

    # The project uses setup.py/pyproject.toml
    format = "pyproject";

    nativeBuildInputs = with pkgs.python311.pkgs; [ setuptools ];

    # Install pytest for testing but don't run tests in build
    nativeCheckInputs = with pkgs.python311.pkgs; [ pytest ];

    # Create a wrapper script that sets environment variables
    postInstall = ''
      mkdir -p $out/bin
      cat > $out/bin/feed-generator <<'EOF'
      #!${pkgs.bash}/bin/bash
      set -e

      # Set default environment variables
      export FEEDGEN_HOST="${cfg.host}"
      export FEEDGEN_PORT="${toString cfg.port}"
      export FEEDGEN_DB_HOST="${cfg.surrealdbHost}"
      export FEEDGEN_DB_PORT="${toString cfg.surrealdbPort}"
      export FEEDGEN_DB_USER="${cfg.surrealdbUser}"
      export FEEDGEN_DB_PASSWORD="${cfg.surrealdbPassword}"

      # Run the Flask application
      cd ${feedGeneratorPackage}/lib/python3.11/site-packages/feed_generator
      exec ${pkgs.python311}/bin/python -m server "$@"
      EOF

      chmod +x $out/bin/feed-generator
    '';
  };

in
{
  options.services.feed-generator = {
    enable = mkEnableOption "Bluesky feed generator server";

    package = mkOption {
      type = types.nullOr types.package;
      default = null;
      description = ''
        Custom package for the feed generator. If null, the feed generator
        will be built from the feed-generator directory.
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

    # SurrealDB connection settings (for the Python server)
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
      type = types.str;
      default = "root";
      description = "SurrealDB username";
    };

    surrealdbPassword = mkOption {
      type = types.str;
      default = "";
      description = "SurrealDB password";
    };

    openFirewall = mkOption {
      type = types.bool;
      default = false;
      description = "Open the feed generator port in the firewall";
    };

    # Production-specific settings
    workers = mkOption {
      type = types.int;
      default = 1;
      description = "Number of worker processes (use gunicorn in production)";
    };

    logLevel = mkOption {
      type = types.enum [ "debug" "info" "warning" "error" "critical" ];
      default = "info";
      description = "Log level for the feed generator";
    };
  };

  config = mkIf cfg.enable {
    systemd.services.feed-generator = {
      description = "Bluesky feed generator server";
      after = [
        "network.target"
        "surrealdb-feed.service"
        "indexer-feed.service"
      ];
      wants = [
        "surrealdb-feed.service"
        "indexer-feed.service"
      ];
      wantedBy = [ "multi-user.target" ];

      path = with pkgs; [ coreutils curl ];

      environment = {
        FEEDGEN_HOST = cfg.host;
        FEEDGEN_PORT = toString cfg.port;
        FEEDGEN_DB_HOST = cfg.surrealdbHost;
        FEEDGEN_DB_PORT = toString cfg.surrealdbPort;
        FEEDGEN_DB_USER = cfg.surrealdbUser;
        FEEDGEN_DB_PASSWORD = cfg.surrealdbPassword;
        LOG_LEVEL = cfg.logLevel;
      };

      preStart = ''
        # Wait for SurrealDB to be healthy
        echo "Waiting for SurrealDB at ${cfg.surrealdbHost}:${toString cfg.surrealdbPort}..."
        for i in {1..60}; do
          if curl -sf http://${cfg.surrealdbHost}:${toString cfg.surrealdbPort}/health >/dev/null 2>&1; then
            echo "SurrealDB is ready"
            break
          fi
          sleep 2
        done

        # Wait for indexer to be healthy (optional but good practice)
        echo "Waiting for indexer..."
        sleep 5
      '';

      serviceConfig = let
        # For production, use gunicorn with multiple workers
        # For dev/low-traffic, use the built-in Flask server
        useGunicorn = cfg.workers > 1;

        pythonPackage = if cfg.package != null then cfg.package else feedGeneratorPackage;
        gunicorn = pkgs.python311.pkgs.gunicorn;
      in {
        # Use gunicorn for production, Flask dev server for single-worker setups
        ExecStart = if useGunicorn
          then "${gunicorn}/bin/gunicorn --bind ${cfg.host}:${toString cfg.port} --workers ${toString cfg.workers} --access-logfile - --error-logfile - --log-level ${cfg.logLevel} 'server:app'"
          else "${pythonPackage}/bin/feed-generator";

        WorkingDirectory = if cfg.package != null then cfg.package else feedGeneratorPackage;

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