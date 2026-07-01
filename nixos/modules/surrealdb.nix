{ config, lib, pkgs, ... }:

with lib;

let
  cfg = config.services.surrealdb-feed;

  # Format extraFlags from structured options
  extraFlags = concatLists (mapAttrsToList (name: value:
    if value == null then [] else ["--${name}" (toString value)]
  ) {
    inherit (cfg) user pass;
  });

in
{
  options.services.surrealdb-feed = {
    enable = mkEnableOption "SurrealDB for feed generator";

    package = mkOption {
      type = types.package;
      default = pkgs.surrealdb;
      description = "The surrealdb package to use";
    };

    dbPath = mkOption {
      type = types.str;
      default = "rocksdb:///var/lib/surrealdb-feed/";
      description = ''
        The path that surrealdb will write data to.
        Use "memory" for in-memory storage.
        Example: "rocksdb:///var/lib/surrealdb-feed/"
      '';
    };

    host = mkOption {
      type = types.str;
      default = "127.0.0.1";
      description = "The host that surrealdb will bind to";
    };

    port = mkOption {
      type = types.port;
      default = 8000;
      description = "The port that surrealdb will bind to";
    };

    user = mkOption {
      type = types.str;
      default = "root";
      description = "Username for database authentication";
    };

    pass = mkOption {
      type = types.str;
      default = "";
      description = "Password for database authentication";
    };

    openFirewall = mkOption {
      type = types.bool;
      default = false;
      description = "Open the SurrealDB port in the firewall";
    };
  };

  config = mkIf cfg.enable {
    systemd.services.surrealdb-feed = {
      description = "SurrealDB for feed generator";
      after = [ "network.target" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        ExecStart = "${cfg.package}/bin/surreal start --bind ${cfg.host}:${toString cfg.port} ${concatStringsSep " " extraFlags} -- ${cfg.dbPath}";
        DynamicUser = true;
        Restart = "on-failure";
        StateDirectory = "surrealdb-feed";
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