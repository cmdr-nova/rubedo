{
  symlinkJoin,
  makeWrapper,
  tui,
  daemon,
  web,
  render,
  usageCore,
}:
symlinkJoin {
  name = "albedo-${tui.version}";
  paths = [tui daemon];
  nativeBuildInputs = [makeWrapper];
  postBuild = ''
    rm $out/bin/albedo
    makeWrapper ${tui}/bin/albedo $out/bin/albedo \
      --set-default ALBEDO_DAEMON ${daemon}/bin/albedo-daemon \
      --set-default ALBEDO_WEB_DIST ${web}
  '';
  passthru = {
    inherit daemon tui render usageCore web;
  };
  meta =
    tui.meta
    // {
      description = "coding agent daemon with a Charm terminal client";
    };
}
