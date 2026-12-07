# cargo-pgrx 0.20.1.
#
# ParadeDB 0.27.1 pins `pgrx = "=0.20.1"`, which nixpkgs does not carry yet
# (and nixpkgs' unpinned `cargo-pgrx` moves independently). Mirrors nixpkgs
# (pkgs/development/tools/rust/cargo-pgrx); drop once nixpkgs carries a pinned
# `cargo-pgrx_0_20_1`.
{
  fetchCrate,
  git,
  lib,
  openssl,
  pkg-config,
  rustPlatform,
  zstd,
}:

rustPlatform.buildRustPackage (finalAttrs: {
  pname = "cargo-pgrx";
  version = "0.20.1";

  __structuredAttrs = true;

  src = fetchCrate {
    inherit (finalAttrs) pname version;
    hash = "sha256-VH1tfvWr54Bp4VGsyjuEdfE1TW0tgvhCCQiDTH2dQ2A=";
  };

  cargoHash = "sha256-SVOezOIQwhr9otRQ6vFZaMw0Dywjc8XccmUrIjXj6/I=";

  nativeBuildInputs = [ pkg-config ];
  nativeCheckInputs = [ git ];
  buildInputs = [
    openssl
    zstd
  ];

  preCheck = ''
    export PGRX_HOME=$(mktemp -d)
  '';

  checkFlags = [
    # requires pgrx to be properly initialized with cargo pgrx init
    "--skip=object_utils::tests::parses_managed_postmasters"
    # requires tests/fixtures/workspace, which is not in the crate
    "--skip=command::upgrade::tests::find_package_manifest_in_workspace"
    "--skip=command::upgrade::tests::process_workspace_manifest"
    "--skip=command::upgrade::tests::process_workspace_package_manifest"
    # requires ../tools/pgrx-collect-partial-bundle.sh, which is not in the crate
    "--skip=a_collected_partial_bundle_supplies_headers_to_the_build"
    "--skip=read_only_headers_are_collected"
  ];

  meta = {
    description = "Build Postgres Extensions with Rust";
    homepage = "https://github.com/pgcentralfoundation/pgrx";
    changelog = "https://github.com/pgcentralfoundation/pgrx/releases/tag/v${finalAttrs.version}";
    license = lib.licenses.mit;
    mainProgram = "cargo-pgrx";
  };
})
