{
  lib,
  stdenv,
  callPackage,
  gleam,
  beamPackages,
  makeWrapper,
  src,
}: let
  deps = callPackage ../../nix/packages/gleam-deps.nix {} (builtins.fromTOML (builtins.readFile (src + "/manifest.toml")));
in
  stdenv.mkDerivation {
    pname = "albedo-lint";
    inherit (builtins.fromTOML (builtins.readFile (src + "/gleam.toml"))) version;
    inherit src;
    nativeBuildInputs = [gleam beamPackages.erlang makeWrapper];
    buildPhase = ''
      runHook preBuild
      ${deps.stage}
      gleam export erlang-shipment
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      mkdir -p $out/lib/albedo-lint $out/bin
      cp -R build/erlang-shipment/. $out/lib/albedo-lint/
      makeWrapper $out/lib/albedo-lint/entrypoint.sh $out/bin/albedo-lint \
        --add-flags run \
        --prefix PATH : ${lib.makeBinPath [beamPackages.erlang]}
      runHook postInstall
    '';
    meta = {
      description = "Gleam linter for development checks (glinter with albedo's own rules, tools/lint)";
      license = lib.licenses.mit;
      mainProgram = "albedo-lint";
      platforms = lib.platforms.unix;
    };
  }
