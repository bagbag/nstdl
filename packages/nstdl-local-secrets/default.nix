# Host-local secret synchronization, inspection, and rotation (see
# modules/nixos/secrets.nix).
{
  lib,
  writers,
  runCommand,
  makeWrapper,
  python3,
  manifest,
  systemctl ? null,
}:
let
  script = writers.writePython3 "nstdl-local-secrets" { flakeIgnore = [ "E501" ]; } (
    builtins.readFile ./nstdl_local_secrets.py
  );
in
runCommand "nstdl-local-secrets"
  {
    nativeBuildInputs = [ makeWrapper ];
    meta.mainProgram = "nstdl-local-secrets";
    passthru.tests.unit = runCommand "nstdl-local-secrets-unit-tests" { nativeBuildInputs = [ python3 ]; } ''
      cp ${./nstdl_local_secrets.py} nstdl_local_secrets.py
      cp ${./test_nstdl_local_secrets.py} test_nstdl_local_secrets.py
      python3 -m unittest -v test_nstdl_local_secrets 2>&1
      touch "$out"
    '';
  }
  ''
    makeWrapper ${script} "$out/bin/nstdl-local-secrets" \
      --set NSTDL_LOCAL_SECRETS_MANIFEST ${manifest} \
      ${lib.optionalString (systemctl != null) "--set NSTDL_SYSTEMCTL ${systemctl}"}
  ''
