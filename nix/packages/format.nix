{
  buildNpmPackage,
  makeWrapper,
  nodejs,
  src,
}:
buildNpmPackage {
  pname = "albedo-format";
  version = "1.0.0";
  inherit src;

  npmDepsHash = "sha256-+yU6+DFemn84E5SCwRI1JNJ2n2fHGe1keaYUYZOCAfw=";
  dontNpmBuild = true;
  nativeBuildInputs = [makeWrapper];

  postInstall = ''
    makeWrapper ${nodejs}/bin/node "$out/bin/prettier" \
      --add-flags "$out/lib/node_modules/albedo-format/node_modules/prettier/bin/prettier.cjs" \
      --add-flags "--plugin $out/lib/node_modules/albedo-format/node_modules/prettier-plugin-svelte/plugin.js"
  '';

  meta.mainProgram = "prettier";
}
