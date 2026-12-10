{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.nstdl.paradedb;

  # Build the extension in the host's package set with rustc 1.100 (ParadeDB
  # 0.28's MSRV) and a pinned cargo-pgrx: postgres loads it next to the host's
  # glibc.
  rustToolchain = pkgs.rustPackages_1_100;

  # Scoped to this evaluation rather than `nixpkgs.overlays`, which would put
  # every Rust package on the host through a different compiler.
  # `buildPgrxExtension` picks it up because it is `callPackage`d from this
  # same set.
  rustPkgs = pkgs.extend (
    _: prev: {
      rustPlatform = prev.makeRustPlatform { inherit (rustToolchain) cargo rustc; };
    }
  );

  cargo-pgrx = rustPkgs.callPackage ../../../packages/cargo-pgrx.nix { };

  pg_search = rustPkgs.callPackage ../../../packages/pg-search.nix {
    inherit cargo-pgrx;
    # Built against the host's own PostgreSQL, not the one in `rustPkgs`.
    postgresql = config.services.postgresql.package;
  };
in
{
  options.services.nstdl.paradedb = {
    enable = lib.mkEnableOption ''
      ParadeDB `pg_search` (BM25 full-text search).

      Tracks ParadeDB 0.28.0 rather than the older build in nixpkgs, so
      development and production run the same `pg_search`. From 0.28.0
      `pg_search` no longer requires `pgvector`; databases that still use
      `vector` must add `services.postgresql.extensions = ps: [ ps.pgvector ];`.

      Makes the extension available and preloads it. Creating it in a database
      is `services.nstdl.postgresql.databases.<name>.extensions`
    '';
  };

  config = lib.mkIf cfg.enable {
    services.postgresql = {
      extensions = _ps: [ pg_search ];

      # pg_search writes its index from a background worker; unpreloaded,
      # creating a BM25 index hangs or drops the connection. No `mkDefault`:
      # the option merges by concatenation, so a default would be discarded as
      # soon as anything else preloads a library.
      settings.shared_preload_libraries = [ "pg_search" ];

      # The unit denies `@resources`, and preloading pg_search calls `mbind`
      # from it: without this, postgres is killed with SIGSYS at startup. Only
      # the one call is re-allowed, as nixpkgs does for citus.
      systemCallFilter.mbind = true;
    };
  };
}
