{
  lib,
  stdenv,
  callPackage,
  gleam,
  beamPackages,
  python311,
  bash,
  coreutils,
  ripgrep,
  makeWrapper,
  chrome-headless-shell,
  render,
  usageCore,
}: let
  inherit (beamPackages) erlang;
  # esqlite loads the pc plugin during its Rebar3 build, which cannot fetch
  # plugins from Hex inside the Nix sandbox.
  rebar3 = beamPackages.rebar3WithPlugins {plugins = [beamPackages.pc];};
  workspace = callPackage ./workspace-packages.nix {};
  daemonSource = lib.fileset.toSource {
    root = ../..;
    fileset = lib.fileset.unions [
      ../../apps/albedo/gleam.toml
      ../../apps/albedo/manifest.toml
      ../../apps/albedo/src
      ../../vendor
      workspace.sources
      (lib.fileset.fileFilter (file: !file.hasExt "pyc") ../../python)
      (lib.fileset.fileFilter (file: !file.hasExt "pyc") ../../apps/albedo/priv)
    ];
  };
  deps = callPackage ./gleam-deps.nix {} (builtins.fromTOML (builtins.readFile ../../apps/albedo/manifest.toml));
in
  stdenv.mkDerivation {
    pname = "albedo-server";
    version = "1.0.0";
    src = daemonSource;
    sourceRoot = "source/apps/albedo";
    nativeBuildInputs = [gleam erlang rebar3 makeWrapper];
    buildPhase = ''
      runHook preBuild
      export HOME="$TMPDIR/home"
      mkdir -p "$HOME"
      rm priv/python
      cp -R ../../python priv/python
      ${deps.stage}
      gleam export erlang-shipment
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      mkdir -p $out/lib/albedo $out/bin
      cp -R build/erlang-shipment/. $out/lib/albedo/
      # Kernels import this python from the read-only store, where Python
      # cannot cache bytecode, so each would compile it again (megabytes per
      # kernel). Hash-checked, because the store resets every mtime.
      ${python311}/bin/python3 -m compileall -q --invalidation-mode checked-hash \
        $out/lib/albedo/albedo/priv/python
      mkdir -p $out/lib/albedo/albedo/priv/bin
      ln -s ${render}/bin/albedo-render $out/lib/albedo/albedo/priv/bin/albedo-render
      ln -s ${usageCore}/bin/usage $out/lib/albedo/albedo/priv/bin/usage
      makeWrapper $out/lib/albedo/albedo/priv/bin/albedo-daemon $out/bin/albedo-daemon \
        --add-flags "$out/lib/albedo/entrypoint.sh run" \
        --set-default ALBEDO_BUILD $out/bin/albedo-daemon \
        --prefix PATH : ${lib.makeBinPath [erlang python311 bash coreutils ripgrep render chrome-headless-shell]}
      runHook postInstall
    '';
    # Sealed last: fixup rewrites shebangs and strips files under priv.
    postFixup = ''
      ALBEDO_BUILD_APP="$out/lib/albedo/albedo" ${erlang}/bin/erl +S 2:2 \
        -pa "$out/lib/albedo"/*/ebin -noshell \
        -eval 'application:ensure_all_started(crypto), {ok, nil} = albedo@daemon@build_identity:seal_build(unicode:characters_to_binary(os:getenv("ALBEDO_BUILD_APP"))), halt().'
    '';
    meta = {
      description = "coding agent daemon with its runtime and native helpers";
      license = with lib.licenses; [agpl3Only classpathException20];
      mainProgram = "albedo-daemon";
      platforms = lib.platforms.unix;
    };
  }
