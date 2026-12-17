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
          # complexipy 9.0.0 lacks a cp315 aarch64-linux wheel on PyPI, so supply
          # Cargo/maturin inputs whenever uv2nix falls back to its sdist.
          complexipy = prev.complexipy.overrideAttrs (old:
            lib.optionalAttrs (!(lib.hasSuffix ".whl" (old.src.name or ""))) {
              cargoDeps = pkgs.rustPlatform.fetchCargoVendor {
                inherit (old) pname version src;
                hash = "sha256-x9+JnSvtMFI42YOM5+S2nf67eN3lwprGwk2czA+OfL0=";
              };
              nativeBuildInputs =
                (old.nativeBuildInputs or [])
                ++ [
                  pkgs.cargo
                  pkgs.pkg-config
                  pkgs.rustPlatform.cargoSetupHook
                  pkgs.rustPlatform.maturinBuildHook
                  pkgs.rustc
                ];
              buildInputs = (old.buildInputs or []) ++ [pkgs.oniguruma];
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
    photonTestEnv = pythonSet.mkVirtualEnv "albedo-photon-python-test" workspace.deps.all;
    uvLockSrc = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [
        ./pyproject.toml
        ./uv.lock
      ];
    };
    pythonSrc = lib.fileset.toSource {
      root = ../.;
      fileset = lib.fileset.unions [
        ../pyproject.toml
        (lib.fileset.fileFilter (file: file.hasExt "py") ../python)
        (lib.fileset.fileFilter (file: file.hasExt "py") ../test)
        (lib.fileset.fileFilter (file: file.hasExt "py") ../e2e)
        (lib.fileset.fileFilter (file: file.hasExt "py") ../perf)
        (lib.fileset.fileFilter (file: file.hasExt "py") ../extensions)
        ../packages/albedo_file/priv/contained_read.py
        ../scripts/api-reference.py
        ../cli/test/e2e/login_service_stub.py
      ];
    };
  in {
    packages.albedo-photon-python = pythonSet.mkVirtualEnv "albedo-photon-python" {albedo-kernel = ["photon"];};
    packages.albedo-photon-python-test = photonTestEnv;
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
    checks = {
      python-uv-lock =
        pkgs.runCommand "albedo-python-uv-lock" {
          nativeBuildInputs = [pkgs.uv];
        } ''
          export HOME=$(mktemp -d)
          cd ${uvLockSrc}
          uv lock --check --offline --no-cache \
            --python ${python}/bin/python \
            --python-preference only-system \
            --no-python-downloads
          touch "$out"
        '';
      python-types = pkgs.runCommand "albedo-python-types" {} ''
        export HOME=$(mktemp -d)
        cd ${pythonSrc}
        ${photonTestEnv}/bin/ty check --python ${photonTestEnv}/bin/python3
        touch "$out"
      '';
      python-lint-types = pkgs.runCommand "albedo-python-lint-types" {} ''
        cd ${pythonSrc}
        ${python}/bin/python3 test/checks/lint_types.py
        touch "$out"
      '';
      python-layers = pkgs.runCommand "albedo-python-layers" {} ''
        export HOME=$(mktemp -d)
        export PATH="${pkgs.ruff}/bin:${photonTestEnv}/bin:$PATH"
        cd ${pythonSrc}
        bash ${../test/checks/python-layers.sh}
        touch "$out"
      '';
      python-dead-code = pkgs.runCommand "albedo-python-dead-code" {} ''
        cd ${pythonSrc}
        ${photonTestEnv}/bin/python3 test/checks/dead_code.py
        touch "$out"
      '';
      python-complexity = pkgs.runCommand "albedo-python-complexity" {} ''
        export HOME=$(mktemp -d)
        cd ${pythonSrc}
        ${photonTestEnv}/bin/complexipy --plain --cache-dir "$HOME/complexipy-cache"
        touch "$out"
      '';
    };
  };
}
