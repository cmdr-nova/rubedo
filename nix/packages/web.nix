{
  lib,
  buildNpmPackage,
}:
# The browser client `albedo web` serves: a static Vite build of web/.
buildNpmPackage {
  pname = "albedo-web";
  version = "1.0.0";
  src = lib.fileset.toSource {
    root = ../../web;
    fileset = lib.fileset.unions [
      ../../web/package.json
      ../../web/package-lock.json
      ../../web/index.html
      ../../web/public
      ../../web/svelte.config.js
      ../../web/tsconfig.json
      ../../web/vite.config.ts
      ../../web/src
    ];
  };
  npmDepsHash = "sha256-OjQgdzCrG5A1ZHYRoRt8/CiXYp9Yv9Ujia6m5btIIxE=";
  installPhase = ''
    runHook preInstall
    cp -R dist $out
    runHook postInstall
  '';
  meta = {
    description = "canvas web client for the albedo coding agent";
    license = with lib.licenses; [agpl3Only classpathException20];
    platforms = lib.platforms.unix;
  };
}
