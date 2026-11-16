# The Gleam packages under packages/: every directory there with a gleam.toml.
# Adding one needs no change here. See robot-docs/workspace-packages.md.
{lib}: let
  root = ../../packages;
  names = lib.attrNames (lib.filterAttrs
    (name: type: type == "directory" && builtins.pathExists (root + "/${name}/gleam.toml"))
    (builtins.readDir root));
  dir = name: root + "/${name}";
in {
  inherit root names dir;
  # What a project that depends on them compiles: each package's gleam.toml and
  # src, so a change to a package's tests does not rebuild its dependents.
  sources = lib.fileset.unions (lib.concatMap (name: [
      (dir name + "/gleam.toml")
      (dir name + "/src")
    ])
    names);
}
