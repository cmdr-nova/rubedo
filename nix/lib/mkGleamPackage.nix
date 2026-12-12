{workspace}: {
  dir,
  pythonPlugins ? [],
  rebarPlugins ? [],
  package ? workspace.build dir,
  name ? (builtins.fromTOML (builtins.readFile (dir + "/gleam.toml"))).name,
  check ? true,
}: {
  inherit dir pythonPlugins rebarPlugins package name check;
}
