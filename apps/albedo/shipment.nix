{
  lib,
  stdenv,
  callPackage,
  gleam,
  beamPackages,
  rebar3,
  kernelPython,
  photon,
  bash,
  coreutils,
  ripgrep,
  openssh,
  makeWrapper,
  chrome-headless-shell,
  render,
  usageCore,
}: let
  inherit (beamPackages) erlang;
  workspace = callPackage ../../nix/packages/workspace-packages.nix {};
  daemonSource = lib.fileset.toSource {
    root = ../..;
    fileset = lib.fileset.unions [
      ../../apps/albedo/gleam.toml
      ../../apps/albedo/manifest.toml
      ../../apps/albedo/src
      ../../vendor
      workspace.sources
      (lib.fileset.difference
        (lib.fileset.fileFilter (file: !file.hasExt "pyc") ../../python)
        (lib.fileset.unions [
          ../../python/package.nix
          (lib.fileset.maybeMissing ../../python/.venv)
        ]))
      (lib.fileset.fileFilter (file: !file.hasExt "pyc") ../../apps/albedo/priv)
    ];
  };
  deps = callPackage ../../nix/packages/gleam-deps.nix {} (builtins.fromTOML (builtins.readFile ../../apps/albedo/manifest.toml));
in
  stdenv.mkDerivation {
    pname = "albedo-server";
    inherit (builtins.fromTOML (builtins.readFile ./gleam.toml)) version;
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
      ${kernelPython}/bin/python3 -m compileall -q --invalidation-mode checked-hash \
        $out/lib/albedo/albedo/priv/python
      mkdir -p $out/lib/albedo/albedo/priv/bin
      ln -s ${render}/bin/albedo-render $out/lib/albedo/albedo/priv/bin/albedo-render
      ln -s ${usageCore}/bin/usage $out/lib/albedo/albedo/priv/bin/usage
      makeWrapper $out/lib/albedo/albedo/priv/bin/albedo-daemon $out/bin/albedo-daemon \
        --add-flags "$out/lib/albedo/entrypoint.sh run" \
        --set-default ALBEDO_BUILD $out/bin/albedo-daemon \
        --set ALBEDO_KERNEL_PYTHON ${kernelPython}/bin/python3 \
        --prefix PATH : ${lib.makeBinPath [erlang photon kernelPython bash coreutils ripgrep render chrome-headless-shell]} \
        --suffix PATH : ${lib.makeBinPath [openssh]}
      runHook postInstall
    '';
    # Sealed last: fixup rewrites shebangs and strips files under priv.
    postFixup = ''
      ALBEDO_BUILD_APP="$out/lib/albedo/albedo" ${erlang}/bin/erl +S 2:2 \
        -pa "$out/lib/albedo"/*/ebin -noshell \
        -eval 'application:ensure_all_started(crypto), {ok, nil} = albedo@lifecycle@build_identity:seal_build(unicode:characters_to_binary(os:getenv("ALBEDO_BUILD_APP"))), halt().'
    '';
    meta = {
      description = "coding agent daemon with its runtime and native helpers";
      license = with lib.licenses; [agpl3Only classpathException20];
      mainProgram = "albedo-daemon";
      platforms = lib.platforms.unix;
    };
  }
