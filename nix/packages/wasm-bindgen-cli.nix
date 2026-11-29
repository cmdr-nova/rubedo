# wasm-bindgen's command must be the exact version of the crate that
# native/iroh/Cargo.lock pins. The default in nixpkgs moves on its own, so pick
# the versioned package that matches.
{
  lib,
  pkgs,
}: let
  inherit
    ((lib.findFirst (package: package.name == "wasm-bindgen") null
      (builtins.fromTOML (builtins.readFile ../../native/iroh/Cargo.lock)).package))
    version
    ;
  attr = "wasm-bindgen-cli_${lib.replaceStrings ["."] ["_"] version}";
in
  pkgs.${attr}
  or (throw "nixpkgs has no ${attr} for the wasm-bindgen ${version} in native/iroh/Cargo.lock")
