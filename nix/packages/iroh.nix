{
  lib,
  rustPlatform,
  lld,
  llvmPackages,
  wasm-bindgen-cli,
  browser ? false,
}: let
  root = ../../native/iroh;
in
  rustPlatform.buildRustPackage ({
      pname =
        if browser
        then "albedo-iroh-web"
        else "albedo-iroh";
      inherit ((builtins.fromTOML (builtins.readFile (root + "/Cargo.toml"))).package) version;
      src = lib.fileset.toSource {
        inherit root;
        fileset = lib.fileset.unions [
          (root + "/Cargo.toml")
          (root + "/Cargo.lock")
          (root + "/build-web.sh")
          (root + "/src")
        ];
      };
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
