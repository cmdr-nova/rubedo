# The Gleam packages under packages/: every directory there with a gleam.toml.
# Adding one needs no change here. See robot-docs/workspace-packages.md.
{lib}: let
  # The repository: a package's path dependencies, such as ../albedo_protect
  # or ../../vendor/mist, resolve inside it.
  repo = ../..;
  root = repo + "/packages";
  names = lib.attrNames (lib.filterAttrs
    (name: type: type == "directory" && builtins.pathExists (root + "/${name}/gleam.toml"))
    (builtins.readDir root));
  dir = name: root + "/${name}";
  # What a project that depends on a Gleam package compiles: its gleam.toml,
  # src and priv, so a change to its tests does not rebuild its dependents.
  compiled = path: [
    (path + "/gleam.toml")
    (path + "/src")
    (lib.fileset.maybeMissing (path + "/priv"))
  ];
in {
  inherit repo root names dir compiled;
  sources = lib.fileset.unions (lib.concatMap (name: compiled (dir name)) names);
}
