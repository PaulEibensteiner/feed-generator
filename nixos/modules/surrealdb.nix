{ config, lib, pkgs, ... }:

with lib;

let
  cfg = config.services.surrealdb-feed;

  # Prebuilt SurrealDB binary fetched from upstream GitHub releases.
  #
  # Why we don't use pkgs.surrealdb here:
  # SurrealDB >= 2.0 is BSL-1.1 licensed, and cache.nixos.org is not
  # allowed to redistribute BSL binaries. As a result, pkgs.surrealdb
  # always falls back to a ~10 minute from-source build of SurrealDB
  # and all of its Rust dependencies. The upstream release tarball is
  # a static musl binary, so we just download and patch it (seconds).
  # This mirrors the surrealdbPrebuilt derivation in the project flake.nix
  # devShell so module consumers get the same fast fetch.
  surrealdbPrebuilt =
    let
      version = "3.2.0";
    in
    pkgs.stdenv.mkDerivation {
      pname = "surrealdb";
      inherit version;
      # Note: filename has 'v' prefix in front of version (surreal-v3.2.0...)
      src = pkgs.fetchurl {
        url = "https://github.com/surrealdb/surrealdb/releases/download/v${version}/surreal-v${version}.linux-amd64.tgz";
        # sha256 published on the v3.2.0 GitHub release page
        sha256 = "sha256:9c0a9ae29444f3b144a1261fc923116b0e10a3cbadc478cabc9009b3beb9bb3a";
      };
      nativeBuildInputs = [ pkgs.autoPatchelfHook ];
      buildInputs = [ pkgs.stdenv.cc.cc.lib ];
      dontConfigure = true;
      dontBuild = true;
      sourceRoot = ".";
      installPhase = ''
        runHook preInstall
        mkdir -p $out/bin
        install -Dm755 surreal $out/bin/surreal
        runHook postInstall
      '';
    };

  credentialArg = inlineValue: file:
    if file != null
    then ''"$(${pkgs.coreutils}/bin/head -n 1 ${escapeShellArg (toString file)})"''
    else escapeShellArg inlineValue;

  startScript = pkgs.writeShellScript "surrealdb-feed-start" ''
    exec ${cfg.package}/bin/surreal start \
      --bind ${escapeShellArg "${cfg.host}:${toString cfg.port}"} \
      --username ${credentialArg cfg.user cfg.userFile} \
      --password ${credentialArg cfg.pass cfg.passFile} \
      -- ${escapeShellArg cfg.dbPath}
  '';

in
{
  options.services.surrealdb-feed = {
    enable = mkEnableOption "SurrealDB for feed generator";

    package = mkOption {
      type = types.package;
      default = surrealdbPrebuilt;
      defaultText = literalExpression "prebuilt surreal v3.2.0 binary from GitHub releases";
      description = ''
        The surrealdb package to use. Defaults to a fetchurl of the upstream
        binary (avoids the ~10 minute BSL from-source build of pkgs.surrealdb).
      '';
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
      description = ''
        Inline database username for authentication. Ignored when userFile is set.
      '';
    };

    userFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = ''
        Path to a file (e.g. a sops-nix secret) whose first line is the
        database username. Takes precedence over `user`. Use this in
        production instead of baking the username into the Nix store.
      '';
    };

    pass = mkOption {
      type = types.str;
      default = "";
      description = ''
        Inline database password for authentication. Ignored when passFile
        is set.
      '';
    };

    passFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = ''
        Path to a file (e.g. a sops-nix secret) whose first line is the
        database password. Takes precedence over `pass`. Use this in
        production instead of baking the password into the Nix store.
      '';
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

      # RocksDB tuning for stability on spinning-rust-backed ZFS / loop-mounted
      # ext4, where the SurrealDB 3.2.0 auto-tuned defaults (~45% of host RAM
      # block cache, max_write_buffer_number=32) caused the accept loop to
      # wedge under heavy indexer write load: memory climbed to ~1GiB and the
      # WS RPC accept backlog saturated (LISTEN 7), so feed-generator's
      # websocket handshakes timed out and the feed went offline.
      #
      # These bounds cap RocksDB memory at ~700MiB + overhead while keeping
      # write throughput reasonable. Values are bytes where the env var is
      # bytes-valued; counts are integers.
      #
      # Reference: https://github.com/surrealdb/surrealdb/pull/6045 (3.x env vars)
      environment = {
        # Block cache: ~256MiB (default is ~45% of host = ~14GiB on this box)
        SURREAL_ROCKSDB_BLOCK_CACHE_SIZE = "268435456";
        # Write buffer size per column family: 64MiB (default 128MiB)
        SURREAL_ROCKSDB_WRITE_BUFFER_SIZE = "67108864";
        # Max write buffers in-flight before flush: 4 (default 32, which
        # multiplied by per-buffer size lets the memtables balloon to GiB)
        SURREAL_ROCKSDB_MAX_WRITE_BUFFER_NUMBER = "4";
        # Compaction concurrency: 2 (default 4) -- caps CPU+I/O thrash
        SURREAL_ROCKSDB_MAX_CONCURRENT_SUBCOMPACTIONS = "2";
        # Larger compaction readahead (default 16MiB) -- helps the loop-mounted
        # image where random reads pay double I/O through the parent FS.
        SURREAL_ROCKSDB_COMPACTION_READAHEAD_SIZE = "33554432";
      };

      serviceConfig = {
        ExecStart = startScript;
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