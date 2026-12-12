# Single-node Garage 2 object storage module for devenv.
# Mirrors `nixosModules.garage`, sharing bucket/alias/key assertions and the
# v2 Admin API reconciler (`lib/garage-setup.nix`).
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.nstdl.garage;
  garageSetup = import ../../lib/garage-setup.nix lib;
  runtimePathType = import ../../lib/runtime-path.nix lib;

  garageState = "${config.devenv.state}/garage";

  rpcSecretFile =
    if cfg.rpcSecretFile != null then cfg.rpcSecretFile else "${garageState}/rpc_secret";
  adminTokenFile =
    if cfg.adminTokenFile != null then cfg.adminTokenFile else "${garageState}/admin_token";

  allocatedApiPort = config.processes.garage.ports.s3.value;
  allocatedRpcPort = config.processes.garage.ports.rpc.value;
  allocatedAdminPort = config.processes.garage.ports.admin.value;

  # Match `<host>:<port>` including bracketed IPv6 (`[::]:3902`); leave Unix
  # socket paths untouched without registering a TCP port allocation.
  webMatch = builtins.match "^(.+):([0-9]+)$" cfg.web.bindAddress;
  webIsTcp = webMatch != null;
  webHost = builtins.elemAt webMatch 0;
  webBasePort = lib.toInt (builtins.elemAt webMatch 1);
  webAddr =
    if webIsTcp then
      "${webHost}:${toString config.processes.garage.ports.web.value}"
    else
      cfg.web.bindAddress;

  adminApi = "http://127.0.0.1:${toString allocatedAdminPort}";

  tomlFormat = pkgs.formats.toml { };

  # Zero secrets inside the generated TOML: `rpc_secret_file` and
  # `admin_token_file` point to mode-0600 files under `DEVENV_STATE/garage`.
  garageConfig = tomlFormat.generate "garage.toml" (
    {
      metadata_dir = "${garageState}/meta";
      data_dir = "${garageState}/data";
      db_engine = "lmdb";
      metadata_auto_snapshot_interval = "6h";
      replication_factor = 1;
      consistency_mode = "consistent";
      compression_level = 5;
      rpc_bind_addr = "127.0.0.1:${toString allocatedRpcPort}";
      rpc_public_addr = "127.0.0.1:${toString allocatedRpcPort}";
      rpc_secret_file = rpcSecretFile;
      s3_api = {
        s3_region = cfg.region;
        api_bind_addr = "127.0.0.1:${toString allocatedApiPort}";
        root_domain = ".s3.garage.localhost";
      };
      admin = {
        api_bind_addr = "127.0.0.1:${toString allocatedAdminPort}";
        admin_token_file = adminTokenFile;
      };
    }
    // lib.optionalAttrs cfg.web.enable {
      s3_web = {
        bind_addr = webAddr;
        root_domain = cfg.web.rootDomain;
      };
    }
  );

  reconcileScript = pkgs.writeShellScript "nstdl-garage-setup" (
    ''
      export PATH=${
        lib.makeBinPath [
          pkgs.coreutils
          pkgs.curl
          pkgs.jq
        ]
      }:$PATH
    ''
    + garageSetup.mkReconcileScript {
      inherit adminApi;
      adminTokenPathExpr = lib.escapeShellArg adminTokenFile;
      inherit (cfg) buckets keys;
      keySecretPathExpr =
        id: key:
        if key.secretKeyFile != null then
          lib.escapeShellArg key.secretKeyFile
        else
          lib.escapeShellArg (pkgs.writeText "garage-dev-key-${id}" key.secretKey);
      waitForHealth = true;
    }
  );
in
{
  options.services.nstdl.garage = {
    enable = lib.mkEnableOption ''
      single-node Garage 2 object storage for devenv, declaring buckets, global
      aliases, website settings, quotas, and access keys reconciled through
      Garage's v2 Admin API
    '';

    package = lib.mkPackageOption pkgs "garage_2" { };

    apiPort = lib.mkOption {
      type = lib.types.port;
      default = 3900;
      description = "Loopback TCP port for the S3 API (`127.0.0.1:<port>`).";
    };

    rpcPort = lib.mkOption {
      type = lib.types.port;
      default = 3901;
      description = "Loopback TCP port for Garage RPC (`127.0.0.1:<port>`).";
    };

    adminPort = lib.mkOption {
      type = lib.types.port;
      default = 3903;
      description = "Loopback TCP port for the Garage Admin API (`127.0.0.1:<port>`).";
    };

    rpcSecretFile = lib.mkOption {
      type = lib.types.nullOr runtimePathType;
      default = null;
      description = "Optional file holding the 32-byte hex RPC secret. When null, generated once with mode 0600 under `DEVENV_STATE/garage/rpc_secret`.";
    };

    adminTokenFile = lib.mkOption {
      type = lib.types.nullOr runtimePathType;
      default = null;
      description = "Optional file holding the admin API bearer token. When null, generated once with mode 0600 under `DEVENV_STATE/garage/admin_token`.";
    };

    region = lib.mkOption {
      type = lib.types.str;
      default = "garage";
      description = "S3 region name clients must use.";
    };

    web = {
      enable = lib.mkEnableOption ''
        Garage's web endpoint: anonymous reads of the buckets with
        `website.enable`, chosen by `Host` header
      '';

      bindAddress = lib.mkOption {
        type = lib.types.str;
        default = "127.0.0.1:3902";
        description = "Address and port (IPv4 or bracketed IPv6 such as `[::]:3902`), or Unix socket path, of the web endpoint.";
      };

      rootDomain = lib.mkOption {
        type = lib.types.nonEmptyStr;
        default = ".web.garage.localhost";
        description = "Suffix Garage strips from the `Host` header to find the bucket (`<bucket>.<rootDomain>`).";
      };
    };

    buckets = lib.mkOption {
      default = { };
      description = "Buckets to create, by global alias.";
      type = lib.types.attrsOf garageSetup.bucketSubmodule;
    };

    keys = lib.mkOption {
      default = { };
      description = ''
        Access keys to import, by key ID. Provide either `secretKey` (for
        public local dev constants) or `secretKeyFile` (for private runtime
        secrets). A key's secret is fixed once imported.
      '';
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            secretKey = lib.mkOption {
              type = lib.types.nullOr lib.types.nonEmptyStr;
              default = null;
              description = "Public dev secret key string (copied to the Nix store; for local development constants only). Mutually exclusive with `secretKeyFile`.";
            };
            secretKeyFile = lib.mkOption {
              type = lib.types.nullOr runtimePathType;
              default = null;
              description = "Runtime file holding the secret key. Mutually exclusive with `secretKey`.";
            };
            allow = lib.mkOption {
              type = lib.types.attrsOf (lib.types.listOf (lib.types.enum garageSetup.permissions));
              default = { };
              description = "Permissions per declared bucket. Applied exactly: unlisted permissions are revoked.";
            };
          };
        }
      );
    };
  };

  config = lib.mkIf cfg.enable {
    assertions =
      garageSetup.mkAssertions cfg
      ++ lib.mapAttrsToList (id: key: {
        assertion = (key.secretKey != null) != (key.secretKeyFile != null);
        message = "services.nstdl.garage.keys.${id}: set exactly one of `secretKey` or `secretKeyFile`.";
      }) cfg.keys;

    packages = [ cfg.package ];

    # Lets bare `garage status` / `garage bucket list` work inside `devenv shell`
    # against this environment's generated config, matching `psql`'s `PG*` UX.
    env.GARAGE_CONFIG_FILE = toString garageConfig;

    processes.garage = {
      ports = {
        s3.allocate = cfg.apiPort;
        rpc.allocate = cfg.rpcPort;
        admin.allocate = cfg.adminPort;
      }
      // lib.optionalAttrs (cfg.web.enable && webIsTcp) {
        web.allocate = webBasePort;
      };

      exec = ''
        set -euo pipefail
        mkdir -p ${lib.escapeShellArg "${garageState}/meta"} ${lib.escapeShellArg "${garageState}/data"}
        ${lib.optionalString (cfg.rpcSecretFile == null) ''
          if [ ! -f ${lib.escapeShellArg rpcSecretFile} ]; then
            (umask 077; ${pkgs.openssl}/bin/openssl rand -hex 32 > ${lib.escapeShellArg rpcSecretFile})
          fi
        ''}
        ${lib.optionalString (cfg.adminTokenFile == null) ''
          if [ ! -f ${lib.escapeShellArg adminTokenFile} ]; then
            (umask 077; ${pkgs.openssl}/bin/openssl rand -hex 32 > ${lib.escapeShellArg adminTokenFile})
          fi
        ''}
        # Re-reconcile once on every start/restart (matching NixOS's garage-setup.service)
        # while still letting `.reconciled` suppress repeated Admin API calls on health ticks.
        rm -f ${lib.escapeShellArg "${garageState}/.reconciled"}
        exec ${lib.getExe cfg.package} -c ${garageConfig} server --single-node
      '';

      # Wait for Garage's admin API, then reconcile once per distinct
      # content-addressed `reconcileScript` store path so declarative changes
      # in `devenv.nix`/`devenv.local.nix` apply automatically without
      # hammering the Admin API on repeated health checks.
      ready = {
        exec = ''
          ${pkgs.curl}/bin/curl -sf -o /dev/null ${lib.escapeShellArg "${adminApi}/health"} || exit 1
          marker=${lib.escapeShellArg "${garageState}/.reconciled"}
          if [ "$(cat "$marker" 2>/dev/null || true)" != ${lib.escapeShellArg "${reconcileScript}"} ]; then
            ${reconcileScript} || exit 1
            printf '%s\n' ${lib.escapeShellArg "${reconcileScript}"} > "$marker"
          fi
        '';
        initial_delay = 0;
        period = 1;
        probe_timeout = 30;
        failure_threshold = 30;
      };
    };

    tasks."nstdl:garage-setup" = {
      description = "Reconcile Garage buckets, aliases, website settings, quotas, and keys";
      exec = "${reconcileScript}";
    };
  };
}
