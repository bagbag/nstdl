# Declarative Stalwart provisioning helper (see modules/nixos/features/stalwart.nix).
{
  writers,
  runCommand,
  makeWrapper,
  python3,
  stalwart-cli,
}:
let
  script = writers.writePython3 "nstdl-stalwart" { flakeIgnore = [ "E501" ]; } (
    builtins.readFile ./nstdl_stalwart.py
  );
in
runCommand "nstdl-stalwart"
  {
    nativeBuildInputs = [ makeWrapper ];
    meta.mainProgram = "nstdl-stalwart";
    passthru.tests.unit = runCommand "nstdl-stalwart-unit-tests" { nativeBuildInputs = [ python3 ]; } ''
      cp ${./nstdl_stalwart.py} nstdl_stalwart.py
      cp ${./test_nstdl_stalwart.py} test_nstdl_stalwart.py
      python3 -m unittest -v test_nstdl_stalwart 2>&1
      touch "$out"
    '';
  }
  ''
    makeWrapper ${script} "$out/bin/nstdl-stalwart" \
      --set NSTDL_STALWART_CLI ${stalwart-cli}/bin/stalwart-cli
  ''
