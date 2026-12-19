{
  description = "nstdl - opinionated Nix infrastructure and workstation profiles";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    flake-parts.url = "github:hercules-ci/flake-parts";

    # Stays unstable when consumers move `nixpkgs` to a release (`pkgs.unstable`).
    nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixos-unstable";

    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nix-index-database = {
      url = "github:nix-community/nix-index-database";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nix-flatpak = {
      url = "github:gmodena/nix-flatpak/?ref=v0.7.0";
    };

    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    deploy-rs = {
      url = "github:serokell/deploy-rs";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    agenix-rekey = {
      url = "github:oddlama/agenix-rekey";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.flake-parts.follows = "flake-parts";
    };

    agenix = {
      url = "github:ryantm/agenix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nix-darwin = {
      url = "github:nix-darwin/nix-darwin";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    sleepless = {
      url = "github:bagbag/Sleepless";
      flake = false;
    };
  };

  outputs =
    inputs@{ ... }:
    let
      lib = inputs.nixpkgs.lib;
    in
    {
      flakeModules.default = import ./modules/flake-parts/default.nix { inherit inputs; };

      # Applied to nstdl hosts; exported for configurations built without them.
      overlays.unstable = import ./overlays/unstable.nix { inherit inputs; };

      # Individually consumable, for repositories that are not themselves built
      # on the flake-parts module above, e.g. an application's own NixOS VM
      # test. A NixOS module rather than a package output: the feature builds
      # the extension against `config.services.postgresql.package`, and a bare
      # package would have to guess a PostgreSQL version. A plain path, so it
      # dedupes automatically when imported through both routes.
      nixosModules.paradedb = ./modules/nixos/features/paradedb.nix;

      # Same reason: an application's VM test can run the host's object
      # storage.
      nixosModules.garage = ./modules/nixos/features/garage.nix;

      # Host-local generated secrets (`nstdl.secrets.local`) for standalone
      # NixOS configurations or VM tests.
      nixosModules.secrets = ./modules/nixos/secrets.nix;

      # Declarative Stalwart Mail & Collaboration Server (`services.nstdl.stalwart`)
      # for standalone NixOS configurations or VM tests.
      nixosModules.stalwart = ./modules/nixos/features/stalwart.nix;

      # Reusable builders and devenv modules for local development environments
      # outside NixOS hosts (macOS and Linux).
      lib.mkPgSearch = import ./lib/mk-pg-search.nix;

      devenvModules = {
        paradedb = ./modules/devenv/paradedb.nix;
        garage = ./modules/devenv/garage.nix;
      };

      # Key preparation must also work before a secrets-enabled consumer flake
      # has a declared recipient and can evaluate its own nstdl package.
      packages = lib.genAttrs [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" ] (
        system:
        let
          pkgs = inputs.nixpkgs.legacyPackages.${system};
        in
        {
          prepare-host-key = pkgs.writeShellApplication {
            name = "prepare-host-key";
            runtimeInputs = [
              pkgs.coreutils
              pkgs.git
              pkgs.openssh
              pkgs.rage
            ];
            text = builtins.readFile ./packages/prepare-host-key.sh;
          };
        }
      );

      checks =
        lib.genAttrs [ "x86_64-linux" "aarch64-linux" ] (system: {
          local-secrets = import ./tests/local-secrets.nix {
            pkgs = inputs.nixpkgs.legacyPackages.${system};
            module = ./modules/nixos/secrets.nix;
          };
          garage = import ./tests/garage.nix {
            pkgs = inputs.nixpkgs.legacyPackages.${system};
            module = ./modules/nixos/features/garage.nix;
          };
          postgresql-backup = import ./tests/postgresql-backup.nix {
            pkgs = inputs.nixpkgs.legacyPackages.${system};
            module = ./modules/nixos/features/postgresql.nix;
          };
          paradedb = import ./tests/paradedb.nix {
            pkgs = inputs.nixpkgs.legacyPackages.${system};
            modules = [
              inputs.self.nixosModules.paradedb
              ./modules/nixos/features/postgresql.nix
            ];
          };
        })
        // {
          aarch64-darwin =
            let
              pkgs = inputs.nixpkgs.legacyPackages.aarch64-darwin;
              pgSearch = import ./lib/mk-pg-search.nix {
                inherit pkgs;
                postgresql = pkgs.postgresql_19;
              };
            in
            {
              pg-search = pkgs.postgresql_19.withPackages (_: [ pgSearch ]);
            };
        };
    };
}
