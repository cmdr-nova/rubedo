{
  symlinkJoin,
  makeBinaryWrapper,
  tui,
  daemon,
  server,
  web,
  render,
  usageCore,
  photon,
}:
symlinkJoin {
  name = "albedo-${tui.version}";
  paths = [tui server photon];
  nativeBuildInputs = [makeBinaryWrapper];
  postBuild = ''
    for name in albedo albedo-{acp,tui,web}; do
      rm $out/bin/$name
      makeBinaryWrapper ${tui}/bin/$name $out/bin/$name --inherit-argv0 \
      --prefix PATH : ${photon}/bin \
      --set-default ALBEDO_DAEMON ${daemon}/bin/albedo-daemon \
      --set-default ALBEDO_WEB_DIST ${web}
    done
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
