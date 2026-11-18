{
  symlinkJoin,
  makeBinaryWrapper,
  tui,
  daemon,
  web,
  render,
  usageCore,
  photon,
}:
symlinkJoin {
  name = "albedo-${tui.version}";
  paths = [tui daemon photon];
  nativeBuildInputs = [makeBinaryWrapper];
  postBuild = ''
    rm $out/bin/albedo
    makeBinaryWrapper ${tui}/bin/albedo $out/bin/albedo --inherit-argv0 \
      --prefix PATH : ${photon}/bin \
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
