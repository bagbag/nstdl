# Builds ParadeDB `pg_search` against a caller-supplied PostgreSQL package,
# using Rust 1.100 (ParadeDB 0.28's MSRV) and the pinned `cargo-pgrx` without
# applying a global Rust overlay.
{ pkgs, postgresql }:

let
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

  cargo-pgrx = rustPkgs.callPackage ../packages/cargo-pgrx.nix { };

  pgSearch = rustPkgs.callPackage ../packages/pg-search.nix {
    inherit cargo-pgrx postgresql;
  };
in
# nixpkgs' `buildPgrxExtension` unconditionally marks every extension broken on
# Darwin for `doCheck` SysV shm leaks (NixOS/nix#12548), overriding `meta.broken`
# passed inside it. `pg_search` sets `doCheck = false`, so clear the blanket
# Darwin mark outside `buildPgrxExtension` while keeping the version check.
pgSearch.overrideAttrs (old: {
  meta =
    (old.meta or { })
    // pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isDarwin {
      broken = pkgs.lib.versionOlder postgresql.version "15";
    };
})
