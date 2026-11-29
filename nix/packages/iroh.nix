{
  lib,
  rustPlatform,
  lld,
  llvmPackages,
  pkgs,
  browser ? false,
}: let
  root = ../../native/iroh;
  # wasm-bindgen's command must be the exact version of the crate that the
  # lockfile pins. The default in nixpkgs moves on its own, so pick the
  # versioned package that matches.
  bindgen =
    (lib.findFirst (package: package.name == "wasm-bindgen") null
      (builtins.fromTOML (builtins.readFile (root + "/Cargo.lock"))).package).version;
  bindgenAttr = "wasm-bindgen-cli_${lib.replaceStrings ["."] ["_"] bindgen}";
  wasm-bindgen-cli =
    pkgs.${bindgenAttr}
    or (throw "nixpkgs has no ${bindgenAttr} for the wasm-bindgen ${bindgen} in native/iroh/Cargo.lock");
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
