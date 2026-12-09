_: {
  perSystem = {
    config,
    lib,
    pkgs,
    beamPackages,
    gleam,
    gomod2nix,
    ...
  }: {
    devShells.default = pkgs.mkShell {
      # The native calendar fixture needs named zones even without system zone data.
      TZDIR = "${pkgs.tzdata}/share/zoneinfo";
      UV_TEST_WHEELS = config.packages.albedo-kernel-python.testWheels;
      # test/manual/iroh-pairing drives a browser with it.
      PLAYWRIGHT_MODULE = "${pkgs.playwright-driver}";
      ALBEDO_PHOTON_DEPS = "${config.packages.albedo-photon-python}/lib/python3.15/site-packages";
      ALBEDO_PHOTON_FIXTURE_MODULES = "${pkgs.importNpmLock.buildNodeModules {
        npmRoot = ../e2e/fixtures/photon;
        inherit (pkgs) nodejs;
      }}/node_modules";
      ALBEDO_PHOTON_TEST_PYTHON = "${config.packages.albedo-photon-python-test}/bin/python3";
      packages =
        (with pkgs; [
          go_1_27
          golangci-lint
          gotools
          (gopls.override {buildGoLatestModule = buildGo127Module;})
          uv
          python315
          # Only its executable, which wraps its own dependencies: as a Python
          # package the shell would put them on PYTHONPATH, ahead of the locked
          # kernel test environment's (python/uv.lock).
          (let
            acpTck = python3Packages.buildPythonApplication {
              pname = "acp-tck";
              version = "0.5.0";
              pyproject = true;
              src = fetchFromGitHub {
                owner = "agentclientprotocol";
                repo = "acp-tck";
                rev = "7c71c4d1af0994e73bdc100c9f7f6b98f2319cda";
                hash = "sha256-DoZ+g5XDKKyb0zPzL2qvuFIC8W36Ieb3P30kWV4UuEs=";
              };
              buildPhase = ''
                mkdir -p dist
                ${uv}/bin/uv build-backend build-wheel dist
              '';
              dependencies = with python3Packages; [jsonschema pytest];
            };
          in
            runCommand "acp-tck-bin" {} ''
              mkdir -p $out/bin
              ln -s ${acpTck}/bin/acp-tck $out/bin/acp-tck
            '')
          cocogitto
          # Its executable only, for the same reason.
          (runCommand "pre-commit-bin" {} ''
            mkdir -p $out/bin
            ln -s ${pre-commit}/bin/pre-commit $out/bin/pre-commit
          '')
          ruff
          cargo
          rustc
          lld
          llvmPackages.clang-unwrapped
          llvmPackages.llvm
          nodejs
          ripgrep
          direnv
          jujutsu
          # test/reference-daemon.sh locks its build cache; macOS has no flock.
          flock
        ])
        ++ [
          gleam
          gomod2nix
          beamPackages.erlang
          (beamPackages.rebar3WithPlugins {plugins = [beamPackages.pc];})
          config.packages.albedo-lint
          config.packages.chrome-headless-shell
          config.packages.complexipy
          config.packages.tg
          (pkgs.callPackage ./packages/wasm-bindgen-cli.nix {})
        ]
        ++ lib.attrValues config.treefmt.build.programs;
      # gleam fetches git dependencies under build/packages. A git command there
      # that finds no repository of its own walks up to this checkout's .git,
      # which every worktree shares, and once rewrote its origin and core.bare.
      # Git stops looking at build/.
      shellHook = ''
        # Expose the venv executables without adding either venv's site-packages
        # to PYTHONPATH in every Python process launched from the shell.
        export PATH="${config.packages.albedo-kernel-python-test}/bin:${config.packages.albedo-kernel-python}/bin:$PATH"
        export ALBEDO_KERNEL_PYTHON="''${ALBEDO_KERNEL_PYTHON:-${config.packages.albedo-kernel-python}/bin/python3}"
        if top="$(git rev-parse --show-toplevel 2>/dev/null)"; then
          export GIT_CEILING_DIRECTORIES="$top/apps/albedo/build''${GIT_CEILING_DIRECTORIES:+:$GIT_CEILING_DIRECTORIES}"
        fi
      '';
    };
  };
}
