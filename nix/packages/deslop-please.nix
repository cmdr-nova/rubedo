{
  lib,
  fetchFromGitHub,
  rustPlatform,
}:
rustPlatform.buildRustPackage {
  pname = "deslop-please";
  version = "0.2.0";
  src = fetchFromGitHub {
    owner = "deterministic-machines";
    repo = "deslop-please";
    rev = "18337978d886e819c96e540740fe81cf1ec11c1f";
    hash = "sha256-6473r/tSthtnpYL3xcJYvvPmdIoaHWGjaFvg7CZfQAQ=";
  };
  cargoHash = "sha256-Xi/C7uVhLtL7qE+1VjZriMG9ApJZudg8f6s/rpODVDU=";
  meta = {
    description = "Check module boundaries and test determinism";
    license = lib.licenses.mit;
    mainProgram = "deslop-please";
  };
}
