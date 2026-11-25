{
  lib,
  stdenv,
  callPackage,
  gleam,
  beamPackages,
  makeWrapper,
}: {
  dir,
  pname,
  rebar3 ? null,
  dependencyPatch ? null,
  runtimeInputs ? [],
  meta ? {},
}: let
  manifest = builtins.fromTOML (builtins.readFile (dir + "/manifest.toml"));
  deps = callPackage ../packages/gleam-deps.nix {} manifest;
in
  stdenv.mkDerivation {
    inherit pname;
    inherit (builtins.fromTOML (builtins.readFile (dir + "/gleam.toml"))) version;
    src = lib.fileset.toSource {
      root = dir;
      fileset = lib.fileset.unions (map (path: dir + path) ["/gleam.toml" "/manifest.toml" "/src"]);
    };
    nativeBuildInputs = [gleam beamPackages.erlang makeWrapper] ++ lib.optional (rebar3 != null) rebar3;
    buildPhase = ''
      runHook preBuild
      ${deps.stage}
      ${lib.optionalString (dependencyPatch != null) ''
        patch --batch --fuzz=0 -p1 -d ${lib.escapeShellArg "build/packages/${dependencyPatch.package}"} < ${dependencyPatch.file}
      ''}
      gleam export erlang-shipment
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      mkdir -p "$out/lib/${pname}" "$out/bin"
      cp -R build/erlang-shipment/. "$out/lib/${pname}/"
      makeWrapper "$out/lib/${pname}/entrypoint.sh" "$out/bin/${pname}" \
        --add-flags run \
        --prefix PATH : ${lib.makeBinPath ([beamPackages.erlang] ++ runtimeInputs)}
      runHook postInstall
    '';
    meta = meta // {mainProgram = pname;};
  }
