{
  lib,
  buildNpmPackage,
  irohWeb,
}:
# The browser client: one static Vite build of web/. `albedo web` serves it
# for the daemon on this machine, and a static host serves the same files for
# pairing.
buildNpmPackage {
  pname = "albedo-web";
  version = "1.0.0";
  src = lib.fileset.toSource {
    root = ../../web;
    fileset = lib.fileset.unions [
      ../../web/package.json
      ../../web/package-lock.json
      ../../web/index.html
      ../../web/artifact-frame
      ../../web/public
      ../../web/svelte.config.js
      ../../web/tsconfig.json
      ../../web/vite.config.ts
      ../../web/src
      ../../web/scripts/site-policy.mjs
    ];
  };
  npmDepsHash = "sha256-mZoTZItWoA756fvfZs2HlcGFCZ8ScQDAZgQCgxcQhA0=";
  env = {ALBEDO_IROH_WEB = toString irohWeb;};
  installPhase = ''
    runHook preInstall
    cp -R dist "$out"
    runHook postInstall
  '';
  meta = {
    description = "canvas web client for the albedo coding agent";
    license = with lib.licenses; [agpl3Only classpathException20];
    platforms = lib.platforms.unix;
  };
}
