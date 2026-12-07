{inputs, ...}: {
  perSystem = {
    lib,
    pkgs,
    ...
  }: let
    python = pkgs.python315;
    workspace = inputs.uv2nix.lib.workspace.loadWorkspace {workspaceRoot = ./.;};
    pythonSet =
      (pkgs.callPackage inputs.pyproject-nix.build.packages {inherit python;}).overrideScope
      (lib.composeManyExtensions ([
          inputs.pyproject-build-systems.overlays.wheel
          (workspace.mkPyprojectOverlay {sourcePreference = "wheel";})
        ]
        ++ lib.optional (lib.versionAtLeast python.version "3.15") (final: prev: {
          # The pinned source archive uses the setuptools build backend.
          dill = prev.dill.overrideAttrs (old: {
            outputs = (old.outputs or ["out"]) ++ ["dist"];
            nativeBuildInputs = (old.nativeBuildInputs or []) ++ final.resolveBuildSystem {setuptools = [];};
          });
        })));
    # A role alias must live beside the venv interpreter for CPython to find
    # pyvenv.cfg. The daemon cannot create aliases in the immutable store.
    # pyproject.nix's launcher rewrites argv[0] to pythonX.Y. Use CPython's
    # normal venv link so named processes retain their role and prefix.
    venvLinks = ''
      ln -sfn "${python.interpreter}" "$out/bin/${python.executable}"
      for role in bridge colab discord hook kernel photon-bridge pty signal spare ssh verifier watchdog zygote; do
        ln -s python3 "$out/bin/albedo-$role"
      done
    '';
    # The kernel environment with the test-only dependency groups added. The
    # development shell puts it first on PATH for the test code. A daemon
    # started without ALBEDO_KERNEL_PYTHON runs kernels from it, so it takes
    # the same links. Shipped daemons use albedo-kernel-python, without them.
    testEnv = (pythonSet.mkVirtualEnv "albedo-kernel-python-test" {albedo-kernel = ["test"];}).overrideAttrs {
      postInstall = venvLinks;
    };
  in {
    packages.albedo-photon-python = pythonSet.mkVirtualEnv "albedo-photon-python" {albedo-kernel = ["photon"];};
    packages.albedo-photon-python-test = pythonSet.mkVirtualEnv "albedo-photon-python-test" workspace.deps.all;
    packages.albedo-kernel-python-test = testEnv;
    packages.albedo-kernel-python = (pythonSet.mkVirtualEnv "albedo-kernel-python" workspace.deps.default).overrideAttrs {
      # The loopback SSH tests install from these same wheels without network.
      passthru.testWheels = pkgs.runCommand "albedo-kernel-test-wheels" {} ''
        mkdir -p "$out"
        ${lib.concatMapStringsSep "\n" (
          package:
            if lib.hasSuffix ".whl" (package.src.name or "")
            then ''ln -s ${lib.escapeShellArg package.src} "$out/${package.src.name}"''
            else if package ? dist
            then ''for wheel in ${lib.escapeShellArg package.dist}/*.whl; do ln -s "$wheel" "$out/$(basename "$wheel")"; done''
            else ""
        ) (pythonSet.resolveVirtualEnv workspace.deps.default)}
      '';
      postInstall = venvLinks;
    };
  };
}
