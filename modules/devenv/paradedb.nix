# ParadeDB `pg_search` (BM25 full-text search) module for devenv.
# Mirrors `nixosModules.paradedb`: builds `pg_search` against
# `config.services.postgres.package` and preloads it. Creating the extension
# inside specific databases stays with the consuming project's `devenv.nix`.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.nstdl.paradedb;

  pgSearch = import ../../lib/mk-pg-search.nix {
    inherit pkgs;
    postgresql = config.services.postgres.package;
  };

  preloadedLibraries =
    let
      raw = config.services.postgres.settings.shared_preload_libraries or "";
    in
    if lib.isString raw then map lib.trim (lib.splitString "," raw) else [ ];
in
{
  options.services.nstdl.paradedb = {
    enable = lib.mkEnableOption ''
      ParadeDB `pg_search` (BM25 full-text search) for `services.postgres`.

      Tracks ParadeDB 0.28.0 rather than the older build in nixpkgs, builds
      against `config.services.postgres.package`, and preloads `pg_search`.
      Creating the extension in databases (`CREATE EXTENSION pg_search`) stays
      with the consumer.
    '';
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = config.services.postgres.enable;
        message = "services.nstdl.paradedb.enable requires services.postgres.enable.";
      }
      {
        assertion = lib.elem "pg_search" preloadedLibraries;
        message = "services.nstdl.paradedb requires \"pg_search\" in services.postgres.settings.shared_preload_libraries.";
      }
    ];

    services.postgres = {
      extensions = _ps: [ pgSearch ];
      # devenv's postgres.nix serializes `settings` values as strings, not lists.
      settings.shared_preload_libraries = lib.mkDefault "pg_search";
    };

    tasks."nstdl:paradedb-update" = {
      description = "Update installed pg_search extensions across all databases after a ParadeDB bump";
      exec = ''
        set -euo pipefail
        for db in $(psql -d postgres -X -Atc "SELECT datname FROM pg_database WHERE datallowconn ORDER BY datname"); do
          psql -d "$db" -X -v ON_ERROR_STOP=1 -c "DO \$\$ BEGIN IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_search') THEN ALTER EXTENSION pg_search UPDATE; END IF; END \$\$;"
        done
      '';
    };
  };
}
