{
  buildNpmPackage,
  lib,
  stdenv,
  python3,
}:
buildNpmPackage {
  pname = "albedo-photon";
  version = "1.0.0";
  src = lib.fileset.toSource {
    root = ../../tools/photon;
    fileset = lib.fileset.unions [
      ../../tools/photon/package.json
      ../../tools/photon/package-lock.json
      ../../tools/photon/albedo-photon
      ../../tools/photon/normalize-heic.py
      ../../tools/photon/normalize-photo.js
      ../../tools/photon/bridge.mjs
      ../../tools/photon/markdown.mjs
      ../../tools/photon/spectrum.mjs
    ];
  };
  postPatch = lib.optionalString stdenv.hostPlatform.isLinux ''
    substituteInPlace bridge.mjs --replace-fail "'python3'" "'${python3.withPackages (ps: [ps.pillow-heif])}/bin/python3'"
  '';
  npmDepsHash = "sha256-aRRaX7EHc4p37hlj2dlZlFfdLo4eVEAEwBY/ekYGT9A=";
  dontNpmBuild = true;
  # Keep the executable beside the SDK used by the wire-level fixture.
  postInstall = ''
    ln -sfn ../lib/node_modules/albedo-photon/albedo-photon "$out/bin/albedo-photon"
  '';
}
