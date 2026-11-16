# One derivation per workspace package: it compiles the package on its own
# manifest, checks its formatting, and runs its tests. The output holds the
# compiled application and the package's public interface. A package compiles
# each path dependency its manifest locks, a workspace package or a patched
# copy under vendor/, from source at the same place in the repository.
{
  lib,
  stdenv,
  callPackage,
  gleam,
  beamPackages,
}: let
  workspace = callPackage ./workspace-packages.nix {};
  # esqlite, which sqlight wraps, loads the pc plugin during its Rebar3 build,
  # which cannot fetch plugins from Hex inside the Nix sandbox.
  rebar3 = beamPackages.rebar3WithPlugins {plugins = [beamPackages.pc];};
  gleamDeps = callPackage ./gleam-deps.nix {};
  build = name: let
    dir = workspace.dir name;
    config = builtins.fromTOML (builtins.readFile (dir + "/gleam.toml"));
    manifestFile = dir + "/manifest.toml";
    deps = gleamDeps manifestFile;
    # The path dependencies its manifest locks, transitive ones included, by
    # their paths from this package, such as ../albedo_protect or
    # ../../vendor/mist. Their tests are not part of the source.
    local =
      map (p: dir + "/${p.path}")
      (lib.filter (p: p.source == "local") (builtins.fromTOML (builtins.readFile manifestFile)).packages);
  in
    stdenv.mkDerivation {
      pname = name;
      inherit (config) version;
      # Rooted at the repository, so each path dependency's relative path
      # resolves to the same place it does in a checkout.
      src = lib.fileset.toSource {
        root = workspace.repo;
        fileset = lib.fileset.unions (workspace.compiled dir
          ++ [
            manifestFile
            (lib.fileset.maybeMissing (dir + "/test"))
          ]
          ++ lib.concatMap workspace.compiled local);
      };
      sourceRoot = "source/packages/${name}";
      nativeBuildInputs = [gleam beamPackages.erlang rebar3];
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
