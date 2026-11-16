# One derivation per workspace package: it compiles the package on its own
# manifest, checks its formatting, and runs its tests. The output holds the
# compiled application and the package's public interface.
{
  lib,
  stdenv,
  callPackage,
  gleam,
  beamPackages,
}: let
  workspace = callPackage ./workspace-packages.nix {};
  gleamDeps = callPackage ./gleam-deps.nix {};
  build = name: let
    dir = workspace.dir name;
    config = builtins.fromTOML (builtins.readFile (dir + "/gleam.toml"));
    deps = gleamDeps (dir + "/manifest.toml");
  in
    stdenv.mkDerivation {
      pname = name;
      inherit (config) version;
      src = lib.fileset.toSource {
        root = dir;
        fileset = lib.fileset.unions [
          (dir + "/gleam.toml")
          (dir + "/manifest.toml")
          (dir + "/src")
          (lib.fileset.maybeMissing (dir + "/test"))
        ];
      };
      nativeBuildInputs = [gleam beamPackages.erlang];
      buildPhase = ''
        runHook preBuild
        export HOME="$TMPDIR/home"
        mkdir -p "$HOME"
        ${deps.stage}
        gleam build --warnings-as-errors
        runHook postBuild
      '';
      doCheck = true;
      checkPhase = ''
        runHook preCheck
        gleam format --check src test
        gleam test
        runHook postCheck
      '';
      installPhase = ''
        runHook preInstall
        mkdir -p $out/lib/${name}
        cp -R build/dev/erlang/${name}/ebin $out/lib/${name}/
        gleam export package-interface --out $out/package-interface.json
        runHook postInstall
      '';
      meta = {
        description = config.description or "albedo workspace Gleam package ${name}";
        license = map lib.meta.getLicenseFromSpdxId config.licences;
        platforms = lib.platforms.unix;
      };
    };
in
  lib.genAttrs workspace.names build
