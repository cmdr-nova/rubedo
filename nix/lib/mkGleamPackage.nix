{workspace}: {
  dir,
  rebarPlugins ? [],
  package ? workspace.build dir,
  name ? (builtins.fromTOML (builtins.readFile (dir + "/gleam.toml"))).name,
  check ? true,
}: {
  inherit dir rebarPlugins package name check;
}
