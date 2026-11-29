{
  lib,
  rustPlatform,
  lld,
  llvmPackages,
  pkgs,
  browser ? false,
}: let
  root = ../../native/iroh;
  wasm-bindgen-cli = pkgs.callPackage ./wasm-bindgen-cli.nix {};
in
  rustPlatform.buildRustPackage ({
      pname =
        if browser
        then "albedo-iroh-web"
        else "albedo-iroh";
      inherit ((builtins.fromTOML (builtins.readFile (root + "/Cargo.toml"))).package) version;
      # The source keeps the checkout's layout, because tests read fixtures
      # they share with the web client, the CLI, and the daemon's end-to-end
      # tests.
      src = lib.fileset.toSource {
        root = ../..;
        fileset = lib.fileset.unions [
          (root + "/Cargo.toml")
          (root + "/Cargo.lock")
          (root + "/build-web.sh")
          (root + "/src")
          ../../test/fixtures/artifact-file-selectors.json
          ../../test/fixtures/pairing-invitations.json
        ];
      };
      sourceRoot = "source/native/iroh";
      # These tests connect two iroh endpoints over the machine's own network,
      # which the build sandbox on macOS does not allow. The commit gate runs
      # them (test.sh).
      checkFlags = ["--skip=transport_test"];
      cargoLock.lockFile = root + "/Cargo.lock";
      meta =
        {
          description =
            if browser
            then "browser WebAssembly bindings for Albedo's iroh transport"
            else "iroh process that connects paired browsers to the Albedo daemon";
          license = with lib.licenses; [agpl3Only classpathException20];
          platforms = lib.platforms.unix;
        }
        // lib.optionalAttrs (!browser) {mainProgram = "albedo-iroh";};
    }
    // lib.optionalAttrs browser {
      nativeBuildInputs = [lld llvmPackages.clang-unwrapped llvmPackages.llvm wasm-bindgen-cli];
      doCheck = false;
      buildPhase = ''
        runHook preBuild
        bash ./build-web.sh "$out"
        runHook postBuild
      '';
      installPhase = ''
        runHook preInstall
        runHook postInstall
      '';
    })
