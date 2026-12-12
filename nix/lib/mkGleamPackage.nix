{workspace}: {
  dir,
  runtime ? {},
  rebarPlugins ? [],
  package ? workspace.build dir,
  name ? (builtins.fromTOML (builtins.readFile (dir + "/gleam.toml"))).name,
  check ? true,
}: {
  inherit dir runtime rebarPlugins package name check;
}
