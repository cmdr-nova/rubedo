# The dependencies a Gleam manifest locks, staged under build/packages so gleam
# builds offline inside the Nix sandbox. `stage` runs from the project root.
# Takes the parsed manifest, not a file, so a manifest written during
# evaluation is never read back: `nix flake check --no-build` cannot read a
# store path it has not built.
{
  lib,
  fetchurl,
}: manifest: let
  hexPackages =
    map (p: {
      inherit (p) name version;
      archive = fetchurl {
        url = "https://repo.hex.pm/tarballs/${p.name}-${p.version}.tar";
        sha256 = lib.toLower p.outer_checksum;
      };
    })
    (lib.filter (p: p.source == "hex") manifest.packages);
  # Path dependencies (workspace packages and patched copies under vendor/)
  # build from the source tree; gleam only needs them named in the index.
  localPackages = lib.filter (p: p.source == "local") manifest.packages;
  packageIndex = builtins.toFile "packages.toml" ("[packages]\n"
    + lib.concatMapStrings (p: "${p.name} = \"${p.version}\"\n") (hexPackages ++ localPackages)
    + "\n[git]\n");
in {
  stage = ''
    mkdir -p build/packages
    ${lib.concatMapStringsSep "\n" (p: ''
        mkdir -p build/packages/${p.name} "$TMPDIR/hex-${p.name}"
        tar -xf ${p.archive} -C "$TMPDIR/hex-${p.name}"
        tar -xzf "$TMPDIR/hex-${p.name}/contents.tar.gz" -C build/packages/${p.name}
      '')
      hexPackages}
    cp ${packageIndex} build/packages/packages.toml
    # A path dependency whose gleam.toml is newer than its fingerprint file
    # makes gleam resolve versions again, which needs the network. Store
    # sources are dated 1970, so any fingerprint written now is newer.
    ${lib.concatMapStringsSep "\n" (p: "touch build/packages/${p.name}.config_fingerprint") localPackages}
    chmod -R u+w build/packages
  '';
}
