{ inputs }:
{
  config,
  lib,
  nstdlDeployment,
  nstdlNetwork,
  nstdlSecrets,
  nstdlStorage,
  self,
  ...
}:
let
  inherit (lib) mkOption types;
  flakeConfig = config;

  # kind: "nixos", "darwin" or "home". A host profile defined only for the other host platform is
  # reported as platform-only rather than unknown.
  selectProfiles =
    kind: requested:
    let
      profiles = config.nstdl.profiles.${kind};
      otherPlatform = { nixos = "darwin"; darwin = "nixos"; }.${kind} or null;
    in
    map (
      name:
      if profiles ? ${name} then
        profiles.${name}
      else if otherPlatform != null && config.nstdl.profiles.${otherPlatform} ? ${name} then
        throw "nstdl: feature '${name}' is only available on ${otherPlatform} hosts, not ${kind}"
      else
        throw "nstdl: unknown profile '${name}'. Available profiles: ${lib.concatStringsSep ", " (lib.attrNames profiles)}"
    ) requested;

  hostProfiles =
    host:
    [ host.role ]
    ++ host.features
    ++ lib.optional (
      host.platform == "nixos"
      && (host.accounts.users != { } || host.accounts.root.enable || host.accounts.extraSshUsers != [ ])
    ) "accounts";

  hasFeature = feature: host: lib.elem feature host.features;

  homeModulesFor = features: selectProfiles "home" features;

  sshKeysForPeople =
    people: lib.concatMap (person: config.nstdl.accounts.people.${person}.sshKeys) people;

  homeModuleFor =
    platform: host:
    let
      homeUsers = lib.filterAttrs (_: user: user.home.enable) host.accounts.users;
    in
    {
      home-manager.users = lib.mapAttrs (name: user: {
        imports =
          homeModulesFor user.home.features
          ++ lib.optionals (platform == "darwin" && hasFeature "battery-charge-limit" host) [
            ../home-manager/features/batt.nix
          ];
        _module.args.nstdlLocale = host.locale;
        home = {
          username = name;
          homeDirectory =
            if user.home.homeDirectory != null then
              user.home.homeDirectory
            else if platform == "darwin" then
              "/Users/${name}"
            else
              "/home/${name}";
          stateVersion = user.home.stateVersion;
        };
      }) homeUsers;
    };

  hostModuleFor = host: {
    imports = [ (nstdlSecrets.moduleFor host) ];
    nstdl = {
      hostName = host.hostName;
      domain = host.domain;
      user = {
        name = host.accounts.primary;
        authorizedKeys = sshKeysForPeople (
          lib.attrByPath [ host.accounts.primary "people" ] [ ] host.accounts.users
        );
      };
    }
    // lib.optionalAttrs (host.platform == "nixos") {
      virtualization = host.virtualization;
      locale = host.locale;
    }
    //
      lib.optionalAttrs
        (
          host.platform == "nixos"
          && (host.accounts.users != { } || host.accounts.root.enable || host.accounts.extraSshUsers != [ ])
        )
        {
          accounts = {
            role = host.role;
            primary = host.accounts.primary;
            extraSshUsers = host.accounts.extraSshUsers;
            root = {
              enable = host.accounts.root.enable;
              sshKeys = sshKeysForPeople host.accounts.root.sshPeople;
            };
            users = lib.mapAttrs (name: user: {
              inherit (user) administrator;
              sshKeys = sshKeysForPeople user.people;
            }) host.accounts.users;
          };
        };
  };

  nstdlOverlays = [ inputs.self.overlays.unstable ];

  nixosConfigurationFor =
    host:
    inputs.nixpkgs.lib.nixosSystem {
      modules =
        nstdlStorage.importsFor inputs host
        ++ selectProfiles "nixos" (hostProfiles host)
        ++ config.nstdl.hostModules.common
        ++ config.nstdl.hostModules.nixos
        ++ host.extraModules
        ++ [
          { nixpkgs.hostPlatform = host.system; }
          (hostModuleFor host)
          (nstdlStorage.moduleFor host)
          (nstdlNetwork.moduleFor host)
          inputs.home-manager.nixosModules.home-manager
          {
            home-manager = {
              useGlobalPkgs = true;
              useUserPackages = true;
            };
          }
          (homeModuleFor "nixos" host)
          { nixpkgs.overlays = nstdlOverlays; }
          { system.stateVersion = host.systemStateVersion; }
        ];
    };

  darwinConfigurationFor =
    host:
    inputs.nix-darwin.lib.darwinSystem {
      modules =
        selectProfiles "darwin" (hostProfiles host)
        ++ config.nstdl.hostModules.common
        ++ config.nstdl.hostModules.darwin
        ++ host.extraModules
        ++ [
          { nixpkgs.hostPlatform = host.system; }
          (hostModuleFor host)
          inputs.home-manager.darwinModules.home-manager
          {
            home-manager = {
              useGlobalPkgs = true;
              useUserPackages = true;
            };
          }
          (homeModuleFor "darwin" host)
          { nixpkgs.overlays = nstdlOverlays; }
          { system.stateVersion = host.systemStateVersion; }
        ];
    };

  homeConfigurationFor =
    home:
    inputs.home-manager.lib.homeManagerConfiguration {
      pkgs = import inputs.nixpkgs {
        system = home.system;
        config.allowUnfree = true;
        overlays = nstdlOverlays;
      };
      modules =
        selectProfiles "home" home.features
        ++ home.extraModules
        ++ [
          {
            home = {
              username = home.userName;
              homeDirectory = home.homeDirectory;
              stateVersion = home.stateVersion;
            };
          }
        ];
    };

  validHosts = builtins.seq nstdlSecrets.validateAccessHosts (
    lib.mapAttrs (
      name: host:
      if host.platform == "darwin" && host.role != "workstation" then
        throw "nstdl Darwin host '${name}' must use the workstation role"
      else if host.platform == "darwin" && host.virtualization != "none" then
        throw "nstdl Darwin host '${name}' must use virtualization = \"none\""
      else
        builtins.seq (nstdlStorage.validateHost name host) (
          builtins.seq (nstdlNetwork.validateHost name host) (
            builtins.seq (nstdlDeployment.validateHost name host) (
              builtins.seq (nstdlSecrets.validateHostAccess name host) (
                if
                  host.platform == "nixos"
                  && !lib.all (person: config.nstdl.accounts.people ? ${person}) (
                    host.accounts.root.sshPeople
                    ++ lib.concatMap (user: user.people) (lib.attrValues host.accounts.users)
                  )
                then
                  throw "nstdl host '${name}' references an unknown accounts.people entry"
                else
                  nstdlSecrets.validateHost name host
              )
            )
          )
        )
    ) config.nstdl.hosts
  );
in
{
  imports = [
    inputs.flake-parts.flakeModules.nixosConfigurations
    inputs.agenix-rekey.flakeModule
    ./features/core.nix
    ./features/server.nix
    ./features/workstation.nix
    (import ./features/desktop-apps.nix { inherit inputs; })
    ./features/accounts.nix
    (import ./features/developer.nix { inherit inputs; })
    ./features/podman.nix
    ./features/qui.nix
    ./features/battery-charge-limit.nix
    ./features/systemd-sandbox.nix
    ./features/garage.nix
    ./features/paradedb.nix
    ./features/postgresql.nix
    ./features/proxmox-backup.nix
    ./features/remote-access.nix
    ./features/stalwart.nix
    ./features/linux-builder.nix
    (import ./features/sleepless.nix { inherit inputs; })
    ./features/hardware.nix
    ./features/capabilities.nix
    ./storage.nix
    ./network.nix
    ./deployment.nix
    ./secrets.nix
    (import ./features/secrets.nix { inherit inputs; })
  ];

  options.nstdl = {
    accounts.people = mkOption {
      type = types.attrsOf (
        types.submodule { options.sshKeys = mkOption { type = types.listOf types.str; }; }
      );
      default = { };
      description = "Reusable public SSH keys for managed people.";
    };
    profiles = {
      nixos = mkOption {
        type = types.attrsOf types.deferredModule;
        default = { };
        internal = true;
        description = "NixOS profile contributions registered by nstdl features.";
      };
      darwin = mkOption {
        type = types.attrsOf types.deferredModule;
        default = { };
        internal = true;
        description = "Darwin profile contributions registered by nstdl features.";
      };
      home = mkOption {
        type = types.attrsOf types.deferredModule;
        default = { };
        internal = true;
        description = "Home Manager profile contributions registered by nstdl features.";
      };
    };

    hostModules = {
      common = mkOption {
        type = types.listOf types.deferredModule;
        default = [ ];
        description = "Modules included in every nstdl-managed NixOS and Darwin host.";
      };
      nixos = mkOption {
        type = types.listOf types.deferredModule;
        default = [ ];
        description = "Modules included in every nstdl-managed NixOS host.";
      };
      darwin = mkOption {
        type = types.listOf types.deferredModule;
        default = [ ];
        description = "Modules included in every nstdl-managed Darwin host.";
      };
    };

    hosts = mkOption {
      default = { };
      description = "NixOS and nix-darwin hosts assembled by nstdl.";
      type = types.attrsOf (
        types.submodule (
          { name, ... }:
          {
            options = {
              name = mkOption {
                type = types.str;
                default = name;
                readOnly = true;
              };
              platform = mkOption {
                type = types.enum [
                  "nixos"
                  "darwin"
                ];
                description = "The configuration class for this host.";
              };
              system = mkOption {
                type = types.str;
                description = "Nix system identifier, such as x86_64-linux.";
              };
              role = mkOption {
                type = types.enum [
                  "server"
                  "workstation"
                ];
                description = "Exactly one host role.";
              };
              features = mkOption {
                type = types.listOf (
                  types.enum [
                    "developer"
                    "desktop-apps"
                    "messaging"
                    "podman"
                    "qui"
                    "battery-charge-limit"
                    "systemd-sandbox"
                    "garage"
                    "paradedb"
                    "postgresql"
                    "proxmox-backup"
                    "remote-access"
                    "secrets"
                    "stalwart"
                    "sleepless"
                    "intel"
                    "laptop"
                    "foreign-binaries"
                    "container-development"
                    "linux-builder"
                    "remote-desktop"
                    "full-stack-developer"
                    "office-suite"
                    "ai-agent-tools"
                    "apple-development"
                  ]
                );
                default = [ ];
                description = "Additive features layered over the host role.";
              };
              hostName = mkOption {
                type = types.str;
                default = name;
                description = "Network host name.";
              };
              domain = mkOption {
                type = types.nullOr types.str;
                default = null;
                description = "Optional network domain.";
              };
              locale = {
                language = mkOption {
                  type = types.str;
                  default = "en_US.UTF-8";
                  description = "Locale used for messages and the default language.";
                };
                format = mkOption {
                  type = types.str;
                  default = "de_DE.UTF-8";
                  description = "Locale used for regional formatting such as dates, numbers, and paper size.";
                };
                consoleKeyMap = mkOption {
                  type = types.str;
                  default = "de-latin1-nodeadkeys";
                  description = "Linux virtual-console keymap.";
                };
                keyboard = {
                  layout = mkOption {
                    type = types.str;
                    default = "de";
                    description = "Graphical keyboard layout for NixOS workstations.";
                  };
                  variant = mkOption {
                    type = types.str;
                    default = "nodeadkeys";
                    description = "Graphical keyboard variant for NixOS workstations.";
                  };
                };
              };
              virtualization = mkOption {
                type = types.enum [
                  "none"
                  "qemu"
                  "vmware"
                ];
                default = "none";
                description = "NixOS guest environment whose supported agent nstdl enables.";
              };
              systemStateVersion = mkOption {
                type = types.anything;
                description = "Consumer-owned system.stateVersion.";
              };
              accounts = {
                primary = mkOption {
                  type = types.nullOr types.str;
                  default = null;
                };
                root = {
                  enable = mkOption {
                    type = types.bool;
                    default = false;
                    description = "Allow explicit SSH-key-only break-glass root access.";
                  };
                  sshPeople = mkOption {
                    type = types.listOf types.str;
                    default = [ ];
                    description = "Named people whose public SSH keys may access root.";
                  };
                };
                extraSshUsers = mkOption {
                  type = types.listOf types.str;
                  default = [ ];
                };
                users = mkOption {
                  type = types.attrsOf (
                    types.submodule (
                      { name, ... }:
                      {
                        options = {
                          people = mkOption {
                            type = types.listOf types.str;
                            default = [ name ];
                            description = "Named people whose public SSH keys may access this Unix account.";
                          };
                          administrator = mkOption {
                            type = types.bool;
                            default = false;
                          };
                          home = {
                            enable = mkOption {
                              type = types.bool;
                              default = false;
                            };
                            stateVersion = mkOption {
                              type = types.nullOr types.str;
                              default = null;
                            };
                            homeDirectory = mkOption {
                              type = types.nullOr types.str;
                              default = null;
                            };
                            features = mkOption {
                              type = types.listOf (
                                types.enum [
                                  "workstation"
                                  "developer"
                                  "desktop-apps"
                                  "javascript-development"
                                  "python-development"
                                  "native-development"
                                  "database-client"
                                  "developer-extras"
                                  "system-utilities"
                                  "office-tools"
                                  "document-tools"
                                  "creative-media"
                                  "remote-desktop"
                                  "messaging"
                                  "syncthing"
                                  "gnome-extras"
                                  "vscode"
                                  "ai-agent-tools"
                                  "secret-admin"
                                  "full-stack-developer"
                                ]
                              );
                              default = [ ];
                            };
                          };
                        };
                      }
                    )
                  );
                  default = { };
                };
              };
              secrets.hostPubkey = mkOption {
                type = types.nullOr types.nonEmptyStr;
                default = null;
                description = "Public runtime recipient key for this host when the secrets feature is selected.";
              };
              storage = nstdlStorage.hostOption;
              network = nstdlNetwork.hostOption;
              deployment = nstdlDeployment.hostOptions;
              extraModules = mkOption {
                type = types.listOf types.deferredModule;
                default = [ ];
                description = "Host-local NixOS or Darwin modules.";
              };
            };
          }
        )
      );
    };

    homes = mkOption {
      default = { };
      description = "Standalone Home Manager configurations assembled by nstdl.";
      type = types.attrsOf (
        types.submodule {
          options = {
            system = mkOption { type = types.str; };
            userName = mkOption { type = types.str; };
            homeDirectory = mkOption { type = types.str; };
            stateVersion = mkOption { type = types.str; };
            features = mkOption {
              type = types.listOf (
                types.enum [
                  "workstation"
                  "developer"
                  "desktop-apps"
                  "javascript-development"
                  "python-development"
                  "native-development"
                  "database-client"
                  "developer-extras"
                  "system-utilities"
                  "office-tools"
                  "document-tools"
                  "creative-media"
                  "remote-desktop"
                  "messaging"
                  "syncthing"
                  "gnome-extras"
                  "vscode"
                  "ai-agent-tools"
                  "secret-admin"
                  "full-stack-developer"
                ]
              );
              default = [ ];
            };
            extraModules = mkOption {
              type = types.listOf types.deferredModule;
              default = [ ];
            };
          };
        }
      );
    };
  };

  options.flake.darwinConfigurations = mkOption {
    type = types.lazyAttrsOf types.raw;
    default = { };
    description = "nix-darwin configurations, including nstdl-managed and consumer-managed hosts.";
  };

  config = {
    systems = [
      "x86_64-linux"
      "aarch64-linux"
      "aarch64-darwin"
    ];

    perSystem =
      {
        config,
        pkgs,
        system,
        ...
      }:
      let
        # Both deploy facts are derived here, from one source, so they cannot
        # disagree: a flake with no deployable host gets an empty node list
        # *and* no deploy-rs, and `nstdl deploy` then explains itself instead
        # of failing on a missing binary. Only the SSH destination is read
        # per node, never the profile path, so the manifest does not drag a
        # system build into the wrapper.
        deployNodes = lib.mapAttrs (_name: node: {
          inherit (node) hostname sshUser;
        }) flakeConfig.flake.deploy.nodes;
        nstdl = pkgs.callPackage ../../packages/nstdl {
          manifest = pkgs.writeText "nstdl-manifest.json" (
            builtins.toJSON (
              nstdlSecrets.manifest
              // {
                deploy.nodes = deployNodes;
                hosts = lib.mapAttrs (_: host: {
                  inherit (host) platform hostName;
                }) validHosts;
              }
            )
          );
          agenix = lib.getExe config.agenix-rekey.package;
          flakeSource = self.outPath;
          deployRs = if deployNodes == { } then null else inputs.deploy-rs.packages.${system}.default;
          nixosAnywhere = if flakeConfig.flake.nixosConfigurations == { } then null else pkgs.nixos-anywhere;
          nixosInstall =
            if pkgs.stdenv.hostPlatform.isLinux && flakeConfig.flake.nixosConfigurations != { } then
              lib.getExe pkgs.nixos-install
            else
              null;
        };
      in
      {
        # The single entry point; agenix-rekey's own app stays unexposed
        # because its `generate` can silently regenerate existing secrets.
        packages.nstdl = nstdl;
        packages.prepare-host-key = inputs.self.packages.${system}.prepare-host-key;
        apps.nstdl = {
          type = "app";
          program = lib.getExe nstdl;
        };
        checks = nstdlDeployment.checksFor {
          inherit inputs system;
          deploy = flakeConfig.flake.deploy;
        };
      };

    flake = {
      nixosConfigurations = lib.mapAttrs (_name: host: nixosConfigurationFor host) (
        lib.filterAttrs (_name: host: host.platform == "nixos") validHosts
      );

      darwinConfigurations = lib.mapAttrs (_name: host: darwinConfigurationFor host) (
        lib.filterAttrs (_name: host: host.platform == "darwin") validHosts
      );

      deploy.nodes = nstdlDeployment.nodesFor {
        inherit config inputs;
        hosts = validHosts;
      };

      homeConfigurations = lib.mapAttrs (_name: home: homeConfigurationFor home) config.nstdl.homes;
    };
  };
}
