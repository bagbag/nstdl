{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.nstdl.garage;

  rpcSecretFile =
    if cfg.rpcSecretFile != null then
      cfg.rpcSecretFile
    else
      config.nstdl.secrets.local.garage-rpc-secret.path;

  adminTokenFile =
    if cfg.adminTokenFile != null then
      cfg.adminTokenFile
    else
      config.nstdl.secrets.local.garage-admin-token.path;

  adminApi = "http://127.0.0.1:3903";

  garageSetup = import ../../../lib/garage-setup.nix lib;
  runtimePathType = import ../../../lib/runtime-path.nix lib;

  credential = id: "key-${id}";
in
{
  imports = [
    ../secrets.nix
    ./systemd-sandbox.nix
  ];

  options.services.nstdl.garage = {
    enable = lib.mkEnableOption ''
      single-node Garage object storage, listening on loopback only: S3 on
      127.0.0.1:3900, RPC on 3901, admin API on 3903, and with `web.enable`
      the web endpoint on 3902 by default.

      Buckets and keys are declared here and applied by `garage-setup.service`,
      which services using them should require. It creates and grants, and
      never deletes: undeclared buckets and keys are left as they are. For a
      declared bucket, website access, quotas and key permissions follow the
      declaration exactly'';

    package = lib.mkPackageOption pkgs "garage_2" { };

    rpcSecretFile = lib.mkOption {
      type = lib.types.nullOr runtimePathType;
      default = null;
      description = "Optional file holding the RPC secret (32 random bytes, hex-encoded). When null, nstdl generates a host-local secret at `nstdl.secrets.local.garage-rpc-secret`.";
    };

    adminTokenFile = lib.mkOption {
      type = lib.types.nullOr runtimePathType;
      default = null;
      description = "Optional file holding the admin API bearer token. When null, nstdl generates a host-local secret at `nstdl.secrets.local.garage-admin-token`.";
    };

    region = lib.mkOption {
      type = lib.types.str;
      default = "garage";
      description = "S3 region name clients must use.";
    };

    web = {
      enable = lib.mkEnableOption ''
        Garage's web endpoint: anonymous reads of the buckets with
        `website.enable`, chosen by `Host` header. It never lists a bucket,
        but serves every object in one to whoever reaches it'';

      bindAddress = lib.mkOption {
        type = lib.types.str;
        default = "127.0.0.1:3902";
        description = "Address and port, or Unix socket path, of the web endpoint. Off loopback, every website bucket is public to that network.";
      };

      rootDomain = lib.mkOption {
        type = lib.types.nonEmptyStr;
        default = ".web.garage.localhost";
        description = ''
          Suffix Garage strips from the `Host` header to find the bucket
          (`<bucket>.web.garage.localhost`). A host without it is taken as the
          bucket name itself, so a client or proxy sending `Host: <bucket>`
          never needs a matching domain. Defaulted because Garage 2.x refuses
          an `[s3_web]` section without it, its documentation calling it
          optional notwithstanding; the default is Garage's own quick-start
          value, under `.localhost`, which never resolves off the host.
        '';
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
        Access keys to import, by key ID. A key's secret is fixed once imported:
        Garage cannot re-import a key ID, even after deleting it, so replacing a
        secret means declaring a new key ID.
      '';
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            secretKeyFile = lib.mkOption {
              type = runtimePathType;
              description = "File holding the secret key: at least 16 non-space printable ASCII characters.";
            };
            allow = lib.mkOption {
              type = lib.types.attrsOf (lib.types.listOf (lib.types.enum garageSetup.permissions));
              default = { };
              example = {
                media = [
                  "read"
                  "write"
                ];
              };
              description = ''
                Permissions per declared bucket. Applied exactly: a permission
                not listed is revoked, on every declared bucket.
              '';
            };
          };
        }
      );
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = garageSetup.mkAssertions cfg;

    nstdl.secrets.local =
      lib.optionalAttrs (cfg.rpcSecretFile == null) {
        garage-rpc-secret = {
          format = "hex";
          bytes = 32;
          rotate = true;
          restartServices = [ "garage.service" ];
        };
      }
      // lib.optionalAttrs (cfg.adminTokenFile == null) {
        garage-admin-token = {
          format = "hex";
          bytes = 32;
          rotate = true;
          restartServices = [
            "garage.service"
            "garage-setup.service"
          ];
        };
      };

    services.garage = {
      enable = true;
      inherit (cfg) package;
      settings = {
        replication_factor = 1;
        compression_level = lib.mkDefault 5;
        rpc_bind_addr = "127.0.0.1:3901";
        rpc_public_addr = "127.0.0.1:3901";
        rpc_secret_file = "/run/credentials/garage.service/rpc-secret";
        # systemd grants the unit's user read access through an ACL, whose
        # mask shows as group-readable (0440) and trips Garage's 0600 check.
        # The credentials directory is private to the unit either way.
        allow_world_readable_secrets = true;
        s3_api = {
          s3_region = cfg.region;
          api_bind_addr = "127.0.0.1:3900";
        };
        s3_web = lib.mkIf cfg.web.enable {
          bind_addr = cfg.web.bindAddress;
          root_domain = cfg.web.rootDomain;
        };
        admin = {
          api_bind_addr = "127.0.0.1:3903";
          admin_token_file = "/run/credentials/garage.service/admin-token";
        };
      };
    };

    systemd.services.garage.serviceConfig = {
      # Assigns the one-node layout on first start (zone and capacity only
      # weigh nodes against each other), and refuses to start once the layout
      # has moved past version 1 — growing beyond one node means dropping it.
      ExecStart = lib.mkForce "${lib.getExe cfg.package} server --single-node";
      LoadCredential = [
        "rpc-secret:${rpcSecretFile}"
        "admin-token:${adminTokenFile}"
      ];
    };

    systemd.services.garage-setup = {
      description = "Garage buckets and keys";
      after = [ "garage.service" ];
      requires = [ "garage.service" ];
      wantedBy = [ "multi-user.target" ];
      path = [
        pkgs.curl
        pkgs.jq
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        DynamicUser = true;
        RuntimeDirectory = "garage-setup";
        LoadCredential = [
          "admin-token:${adminTokenFile}"
        ]
        ++ lib.mapAttrsToList (id: key: "${credential id}:${key.secretKeyFile}") cfg.keys;
        IPAddressAllow = "localhost";
        IPAddressDeny = "any";
        TimeoutStartSec = "5min";
      };
      # Secrets reach curl and jq only through files: the bearer token in a
      # curl config, bodies on stdin. Nothing secret is in argv or the
      # environment, and the runtime directory is emptied on exit.
      script = garageSetup.mkReconcileScript {
        inherit adminApi;
        adminTokenPathExpr = ''"$CREDENTIALS_DIRECTORY/admin-token"'';
        inherit (cfg) buckets keys;
        keySecretPathExpr = id: _key: ''"$CREDENTIALS_DIRECTORY"/${lib.escapeShellArg (credential id)}'';
        runtimeDirExpr = ''"$RUNTIME_DIRECTORY"'';
        waitForHealth = true;
      };
    };

    services.nstdl.systemd.services.garage-setup.sandbox = {
      enable = true;
      extend.RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
      ];
    };
  };
}
