# pg_search (ParadeDB BM25 search) for PostgreSQL.
#
# Keep this in step with the ParadeDB image in tstdl's
# `container/postgres/Containerfile`; nixpkgs lags behind it.
#
# Derived from nixpkgs (pkgs/servers/sql/postgresql/ext/pg_search.nix); drop
# once the nixpkgs release branches hosts follow carry this version.
{
  buildPgrxExtension,
  cargo-pgrx,
  clang,
  fetchFromGitHub,
  fetchurl,
  lib,
  openblas,
  pkg-config,
  postgresql,
  stdenv,
  writeShellScriptBin,
  zstd,
}:

let
  # paradedb's exact `pgrx` pin (workspace Cargo.toml); cargo-pgrx must match.
  pgrxVersion = "0.20.1";
in
assert lib.assertMsg (cargo-pgrx.version == pgrxVersion)
  "pg_search needs cargo-pgrx ${pgrxVersion}, got ${cargo-pgrx.version}: bump pg_search to a release pinning it, or provide a matching cargo-pgrx.";

buildPgrxExtension (finalAttrs: {
  pname = "pg_search";
  version = "0.28.0";

  src = fetchFromGitHub {
    owner = "paradedb";
    repo = "paradedb";
    tag = "v${finalAttrs.version}";
    hash = "sha256-JuL8tMXF0jyTSsjBUdKlPCvenmoxg39FVLjO6WIh4Ek=";
  };

  cargoHash = "sha256-rVVFD1uXzxdOUqzRlzhP4VwEhfeoukoGS8nPmOEdP8M=";

  inherit postgresql;

  preConfigure =
    let
      # Pre-filled so Lindera's build.rs doesn't download (sandbox). Layout:
      # `<cache>/<crate version>-fmt<DICTIONARY_FORMAT_VERSION>/<file>`; bump
      # with the version (Cargo.lock, lindera-dictionary's metadata.rs).
      linderaCache = "7.2.0-fmt3";

      dict = language: url: filename: hash: {
        inherit filename language;
        source = fetchurl {
          inherit url hash;
        };
      };

      dictionaries = {
        lindera-ko-dic =
          dict "Korean"
            "https://bitbucket.org/eunjeon/mecab-ko-dic/downloads/mecab-ko-dic-2.1.1-20180720.tar.gz"
            "mecab-ko-dic-2.1.1-20180720.tar.gz"
            "sha256-/WLT1tj6hRRVKAZfq61NfLIPayIB5xvkCBpOlwGlszA=";
        lindera-cc-cedict =
          dict "Chinese"
            "https://lindera.dev/CC-CEDICT-MeCab-0.1.0-20261021.tar.gz"
            "CC-CEDICT-MeCab-0.1.0-20261021.tar.gz"
            "sha256-grp5b8l7ZsrpeVeFWlg/3tB2+c2+CtDJl/gpP+G9en8=";
        lindera-ipadic =
          dict "Japanese"
            "https://lindera.dev/mecab-ipadic-2.7.0-20250920.tar.gz"
            "mecab-ipadic-2.7.0-20250920.tar.gz"
            "sha256-p7qfZF/+cJTlauHEqB0QDfj7seKLvheSYi6XKOFi2z0=";
      };
    in
    ''
      export LINDERA_BUILD_DICTIONARY_FROM_SOURCE=1
      export LINDERA_BUILD_DICTIONARY_CACHE_DIR=$TMPDIR/lindera-cache
      mkdir -p $LINDERA_BUILD_DICTIONARY_CACHE_DIR/${linderaCache}
      ${lib.concatMapStringsSep "\n" (dict: ''
        echo "Copying ${dict.language} dictionary to Lindera cache"
        cp ${dict.source} $LINDERA_BUILD_DICTIONARY_CACHE_DIR/${linderaCache}/${dict.filename}
      '') (lib.attrValues dictionaries)}
    '';

  # buildPgrxExtension passes cargoPgrxFlags to both `package` and `stop`, and
  # `stop` rejects packaging flags; pass them only to `package` (matching
  # upstream's nix/pg_search.nix) so cargo-pgrx 0.20 skips RPM/DEB packaging.
  # Preserve `version`: nixpkgs' buildPgrxExtension inspects cargo-pgrx.version.
  cargo-pgrx =
    (writeShellScriptBin "cargo-pgrx" ''
      if [ "$1" = pgrx ] && [ "$2" = package ]; then
        set -- "$@" --no-assemble-unreleased --no-distrib-packages
      fi
      exec ${cargo-pgrx}/bin/cargo-pgrx "$@"
    '')
    // {
      inherit (cargo-pgrx) version;
    };

  # Upstream links Linux with lld, bypassing the ld wrapper that writes the
  # RUNPATH `postFixup` checks.
  postPatch = ''
    substituteInPlace .cargo/config.toml \
      --replace-fail 'rustflags = ["-Clink-arg=-fuse-ld=lld"]' ""
  '';

  cargoPgrxFlags = [
    "--package"
    "pg_search"
  ];

  nativeBuildInputs = [ pkg-config ];

  # pgrx 0.20's bindgen compares headers seen by CLANG_PATH and LIBCLANG_PATH;
  # unwrapped clang.cc matches bindgenHook's libclang without Nix's cc-wrapper
  # injecting hardening flags (_FORTIFY_SOURCE) that libclang does not see.
  env.CLANG_PATH = "${clang.cc}/bin/clang";

  # pgrx 0.20's C-macro frontend rejects unmodeled -f* flags; nixpkgs'
  # randomSeed hook puts -frandom-seed=... into NIX_CFLAGS_COMPILE, which
  # bindgenHook appends to BINDGEN_EXTRA_CLANG_ARGS.
  preBuild = ''
    filtered=()
    for arg in ''${BINDGEN_EXTRA_CLANG_ARGS:-}; do
      [[ $arg == -frandom-seed=* ]] || filtered+=("$arg")
    done
    export BINDGEN_EXTRA_CLANG_ARGS="''${filtered[*]}"
  '';

  # Nixpkgs 26.11's cargoSetupHook links zstd-sys against system libzstd;
  # `superkmeans` (openblas feature, off macOS) links `-lopenblas`.
  buildInputs = [ zstd ] ++ lib.optionals (!stdenv.hostPlatform.isDarwin) [ openblas ];

  # cargo-pgrx links with a build-directory LC_ID_DYLIB on Darwin; rewrite it
  # before Nixpkgs's postFixup ad-hoc signing hook signs the binary.
  preFixup = lib.optionalString stdenv.hostPlatform.isDarwin ''
    install_name_tool -id "$out/lib/pg_search.dylib" "$out/lib/pg_search.dylib"
  '';

  # The library is preloaded: one unresolvable dependency keeps postgres from
  # starting, so fail the build instead.
  postFixup =
    lib.optionalString stdenv.hostPlatform.isElf ''
      so=$out/lib/pg_search.so
      runpath=$(patchelf --print-rpath "$so")
      for needed in $(patchelf --print-needed "$so"); do
        found=
        for dir in ''${runpath//:/ }; do
          if [ -e "$dir/$needed" ]; then found=1; break; fi
        done
        if [ -z "$found" ]; then
          echo "pg_search.so: $needed is not in its RUNPATH; postgres could not preload it" >&2
          exit 1
        fi
      done
    ''
    + lib.optionalString stdenv.hostPlatform.isDarwin ''
      dylib=$out/lib/pg_search.dylib
      id=$(otool -D "$dylib" | tail -n +2 | head -n 1)
      if [ "$id" != "$dylib" ]; then
        echo "pg_search.dylib: unexpected install name '$id' (expected '$dylib')" >&2
        exit 1
      fi
      while IFS= read -r dep; do
        case "$dep" in
          "$dylib"|/usr/lib/*|/System/Library/*) ;;
          /nix/store/*)
            if [ ! -e "$dep" ]; then
              echo "pg_search.dylib: missing store dependency '$dep'; postgres could not preload it" >&2
              exit 1
            fi
            ;;
          *)
            echo "pg_search.dylib: non-portable dependency '$dep'; postgres could not preload it" >&2
            exit 1
            ;;
        esac
      done < <(otool -L "$dylib" | tail -n +2 | awk '{ print $1 }')
      # Verify Nixpkgs's Darwin signing hook attached an ad-hoc signature after
      # our preFixup `install_name_tool -id` rewrite (`codesign` itself is not
      # inside the Darwin sandbox).
      if ! otool -l "$dylib" | grep -q 'cmd LC_CODE_SIGNATURE'; then
        echo "pg_search.dylib: missing LC_CODE_SIGNATURE after fixup" >&2
        exit 1
      fi
    '';

  # pgrx tests try to install the extension into the postgresql store path.
  doCheck = false;

  meta = {
    description = "Transactional Elasticsearch alternative as a PostgreSQL extension";
    homepage = "https://paradedb.com";
    changelog = "https://github.com/paradedb/paradedb/releases/tag/v${finalAttrs.version}";
    license = lib.licenses.agpl3Only;
    broken = lib.versionOlder postgresql.version "15";
    platforms = postgresql.meta.platforms;
  };
})
