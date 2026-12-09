{
  lib,
  fetchFromGitHub,
  oniguruma,
  pkg-config,
  rustPlatform,
}:
rustPlatform.buildRustPackage (finalAttrs: {
  pname = "complexipy";
  version = "9.0.0";
  src = fetchFromGitHub {
    owner = "rohaquinlop";
    repo = "complexipy";
    tag = finalAttrs.version;
    hash = "sha256-rMlqTYknYORjoMD6eOBkMZK3VlolVGBnY2kndJqaeVc=";
  };
  cargoHash = "sha256-x9+JnSvtMFI42YOM5+S2nf67eN3lwprGwk2czA+OfL0=";
  nativeBuildInputs = [pkg-config];
  buildInputs = [oniguruma];
  env.RUSTONIG_SYSTEM_LIBONIG = true;
  cargoBuildFlags = ["-p" "complexipy-cli"];
  # Only build the standalone Rust CLI binary; workspace tests include PyO3/WASM crates.
  doCheck = false;
  meta = {
    description = "Cognitive complexity checker for Python";
    homepage = "https://github.com/rohaquinlop/complexipy";
    license = lib.licenses.mit;
    mainProgram = "complexipy";
    platforms = lib.platforms.unix;
  };
})
