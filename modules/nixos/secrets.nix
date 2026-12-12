# Host-local generated secrets (`nstdl.secrets.local`), created once on the
# host under `/var/lib/nstdl-secrets` for intra-host machine credentials that
# do not belong in git/agenix.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib) mkOption types;

  cfg = config.nstdl.secrets.local;
  secretDir = "/var/lib/nstdl-secrets";
  randomFormats = import ../../lib/secret-formats.nix;

  validName = name: builtins.match "^[A-Za-z0-9][A-Za-z0-9._-]*$" name != null;
  validMode = mode: builtins.match "^0?[46][046]0$" mode != null;
  groupReadableMode = mode: builtins.match "^0?[46][46]0$" mode != null;
  validUnitName = unit: builtins.match "^[A-Za-z0-9][A-Za-z0-9:_.@-]*$" unit != null;

  # Service name in config.systemd.services for a `.service` (or bare) unit,
  # resolving template instances (`foo@bar.service` -> `foo@`); null for other
  # unit suffixes (`.socket`, `.target`, `.timer`, etc.).
  serviceKeyFor =
    unit:
    let
      isService = lib.hasSuffix ".service" unit || !(lib.hasInfix "." unit);
      base = lib.removeSuffix ".service" unit;
      template = builtins.match "^([^@]+@).+$" base;
    in
    if !isService then
      null
    else if config.systemd.services ? ${base} then
      base
    else if template != null && config.systemd.services ? ${builtins.head template} then
      builtins.head template
    else
      base;

  isEphemeralOneshot =
    unit:
    let
      key = serviceKeyFor unit;
      svc = if key != null && config.systemd.services ? ${key} then config.systemd.services.${key} else null;
      sc = if svc != null then svc.serviceConfig or { } else { };
      remain = sc.RemainAfterExit or false;
    in
    svc != null
    && (sc.Type or "simple") == "oneshot"
    && !(remain == true || remain == "yes" || remain == "true");

  unresolvedRestartUnits = lib.unique (
    lib.concatLists (
      lib.mapAttrsToList (
        _: item:
        lib.filter (
          unit:
          let
            key = serviceKeyFor unit;
          in
          key != null
          && !(config.systemd.services ? ${key} && config.systemd.services.${key}.serviceConfig ? ExecStart)
        ) item.restartServices
      ) cfg
    )
  );

  localSecretGroupName =
    name: "local-secret-${builtins.substring 0 16 (builtins.hashString "sha256" name)}";

  groupedSecrets = lib.filterAttrs (_: item: item.users != [ ]) cfg;
  groupNames = map localSecretGroupName (lib.attrNames groupedSecrets);
  duplicateGroupNames = lib.filter (
    group: lib.count (candidate: candidate == group) groupNames > 1
  ) (lib.unique groupNames);

  effectiveMode = item: if item.mode != null then item.mode else if item.users != [ ] then "0440" else "0400";

  manifestFile = pkgs.writeText "nstdl-local-secrets.json" (
    builtins.toJSON {
      directory = secretDir;
      items = lib.mapAttrs (
        name: item:
        let
          sizing = randomFormats.${item.format}.sizing;
        in
        {
          inherit (item) format owner rotate;
          group = if item.users != [ ] then localSecretGroupName name else "root";
          mode = effectiveMode item;
          bytes = if sizing == "bytes" then lib.defaultTo 32 item.bytes else null;
          length = if sizing == "length" then lib.defaultTo 20 item.length else null;
          restartServices = lib.unique item.restartServices;
        }
      ) cfg;
    }
  );

  tool = pkgs.callPackage ../../packages/nstdl-local-secrets {
    manifest = manifestFile;
    systemctl = "${pkgs.systemd}/bin/systemctl";
  };

  statusCommand = pkgs.writeShellScript "nstdl-secret-status" ''
    exec ${lib.getExe tool} status "$@"
  '';

  rotateCommand = pkgs.writeShellScript "nstdl-secret-rotate" ''
    exec ${lib.getExe tool} rotate "$@"
  '';

  itemAssertions = lib.concatLists (
    lib.mapAttrsToList (
      name: item:
      let
        fmt = randomFormats.${item.format};
        mode = effectiveMode item;
      in
      [
        {
          assertion = validName name;
          message = "nstdl.secrets.local.'${name}': name must be path-safe (^[A-Za-z0-9][A-Za-z0-9._-]*$)";
        }
        {
          assertion = validMode mode;
          message = "nstdl.secrets.local.'${name}': mode '${mode}' must be a non-world-accessible, non-executable octal mode (e.g. \"0400\", \"0440\", \"0600\")";
        }
        {
          assertion = item.users == [ ] || groupReadableMode mode;
          message = "nstdl.secrets.local.'${name}': mode '${mode}' must grant group read access when users is non-empty (e.g. \"0440\")";
        }
        {
          assertion = !(fmt.sizing == "bytes" && item.length != null);
          message = "nstdl.secrets.local.'${name}': ${item.format} is sized with bytes, not length";
        }
        {
          assertion = !(fmt.sizing == "length" && item.bytes != null);
          message = "nstdl.secrets.local.'${name}': ${item.format} is sized with length, not bytes";
        }
        {
          assertion = !(item.length != null && item.length < fmt.minimumLength or 0);
          message = "nstdl.secrets.local.'${name}': a ${item.format} length below ${
            toString (fmt.minimumLength or 0)
          } is weaker than 80 bits";
        }
        {
          assertion = item.owner == "root" || config.users.users ? ${item.owner};
          message = "nstdl.secrets.local.'${name}': owner '${item.owner}' is not a declared NixOS user";
        }
        {
          assertion = lib.all (u: u == "root" || config.users.users ? ${u}) item.users;
          message = "nstdl.secrets.local.'${name}': every entry in users must be a declared NixOS user";
        }
        {
          assertion = item.rotate || item.restartServices == [ ];
          message = "nstdl.secrets.local.'${name}': restartServices has no effect while rotate = false";
        }
        {
          assertion = lib.all validUnitName item.restartServices;
          message = "nstdl.secrets.local.'${name}': every entry in restartServices must be a valid systemd unit name";
        }
        {
          assertion = lib.all (u: !isEphemeralOneshot u) item.restartServices;
          message = "nstdl.secrets.local.'${name}': restartServices cannot target a Type=oneshot service without RemainAfterExit = true (systemctl try-restart skips exited oneshots)";
        }
      ]
    ) cfg
  );
in
{
  imports = [ ./commands.nix ];

  options.nstdl.secrets.local = mkOption {
    default = { };
    description = ''
      Host-local random secrets generated once on this host under
      `/var/lib/nstdl-secrets/<name>`. Use for single-host machine credentials
      (such as internal service tokens or loopback RPC keys); keep human
      passwords, external API tokens, and recovery keys in flake-level
      `nstdl.secrets.items` (agenix).
    '';
    type = types.attrsOf (
      types.submodule (
        { name, ... }:
        {
          options = {
            format = mkOption {
              type = types.enum (lib.attrNames randomFormats);
              default = "hex";
              description = "`hex`, `base64` and `base64url` encode random bytes; `alphanumeric` and `alphanumeric-lowercase` draw characters uniformly.";
            };
            bytes = mkOption {
              type = types.nullOr (types.ints.between 16 1024);
              default = null;
              description = "Byte formats only: number of random bytes the value decodes to. Default 32.";
            };
            length = mkOption {
              type = types.nullOr (types.ints.between 1 4096);
              default = null;
              description = "Character formats only: number of characters (at least 80 bits: alphanumeric 14, alphanumeric-lowercase 16). Default 20.";
            };
            owner = mkOption {
              type = types.nonEmptyStr;
              default = "root";
              description = "Unix user owning the generated secret file.";
            };
            mode = mkOption {
              type = types.nullOr types.nonEmptyStr;
              default = null;
              description = "Octal permission mode. Defaults to \"0440\" when `users` is non-empty, else \"0400\".";
            };
            users = mkOption {
              type = types.listOf types.nonEmptyStr;
              default = [ ];
              description = "Unix users granted group read access via a generated group.";
            };
            rotate = mkOption {
              type = types.bool;
              default = false;
              description = "Whether `nstdl secret rotate` may replace the value on this host. Keep false for keys whose change breaks existing data.";
            };
            restartServices = mkOption {
              type = types.listOf types.nonEmptyStr;
              default = [ ];
              description = "Systemd units restarted via `systemctl try-restart` after `nstdl secret rotate`.";
            };
            path = mkOption {
              type = types.str;
              default = "${secretDir}/${name}";
              readOnly = true;
              description = "Runtime path of the generated secret file on the host.";
            };
          };
        }
      )
    );
  };

  config = lib.mkIf (cfg != { }) {
    assertions = itemAssertions ++ [
      {
        assertion = duplicateGroupNames == [ ];
        message = "nstdl.secrets.local has colliding generated secret group names";
      }
    ];

    warnings = lib.optional (unresolvedRestartUnits != [ ]) ''
      nstdl.secrets.local: restartServices names ${
        lib.concatMapStringsSep ", " (u: "'${u}'") unresolvedRestartUnits
      }, which match no declared systemd.services entry with ExecStart. Either a
      unit name is misspelled — in which case `nstdl secret rotate` will fail
      after replacing the secret — or the unit comes from systemd.packages, where
      this warning does not apply.
    '';

    users.groups = lib.mapAttrs' (
      name: item:
      lib.nameValuePair (localSecretGroupName name) {
        members = lib.mkForce (lib.unique item.users);
      }
    ) groupedSecrets;

    # Live switches (`nixos-rebuild switch`, `deploy-rs`) run activationScripts
    # before systemd starts or restarts units, avoiding any race when a new
    # local secret and its consumer service are added together. Stage-2 boot
    # skips this because `/run/systemd/system` does not exist yet and `/var/lib`
    # may be a separate non-neededForBoot mount; the early unit below runs
    # after `local-fs.target`.
    system.activationScripts.nstdl-local-secrets = {
      deps = [
        "users"
        "groups"
      ];
      text = ''
        if [ -d /run/systemd/system ]; then
          ${lib.getExe tool} sync
        fi
      '';
    };

    systemd.services.nstdl-local-secrets = {
      description = "Initialize host-local nstdl secrets";
      after = [
        "local-fs.target"
        "systemd-random-seed.service"
      ];
      before = [
        "sysinit.target"
        "shutdown.target"
      ];
      conflicts = [ "shutdown.target" ];
      wantedBy = [ "sysinit.target" ];
      restartIfChanged = false;
      unitConfig.DefaultDependencies = false;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${lib.getExe tool} sync";
      };
    };

    nstdl.commands.secret = {
      status = {
        program = statusCommand;
        description = "[--check]  report declared host-local secrets and orphans";
      };
      rotate = {
        program = rotateCommand;
        description = "[--yes] NAME  replace a rotatable host-local secret and restart its services";
      };
    };
  };
}
