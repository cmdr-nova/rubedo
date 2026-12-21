{
  symlinkJoin,
  makeBinaryWrapper,
  tui,
  baseDaemon,
  mkServer,
  extensions,
  web,
  render,
  usageCore,
}: let
  daemon = baseDaemon.override {inherit extensions;};
  server = mkServer daemon tui;
in
  symlinkJoin {
    name = "albedo-${tui.version}";
    paths = [tui server];
    nativeBuildInputs = [makeBinaryWrapper];
    postBuild = ''
      for name in albedo albedo-{acp,tui,web}; do
        rm $out/bin/$name
        makeBinaryWrapper ${tui}/bin/$name $out/bin/$name --inherit-argv0 \
        --set-default ALBEDO_DAEMON ${daemon}/bin/albedo-daemon \
        --set-default ALBEDO_WEB_DIST ${web}
      done
      # Rubedo: the same commands under the fork's name. The albedo names stay,
      # so scripts, services and upstream docs keep working.
      for name in albedo albedo-{acp,server,tui,web}; do
        ln -s $name $out/bin/rubedo''${name#albedo}
      done
    '';
    passthru = {
      inherit daemon tui render usageCore web extensions;
    };
    meta =
      tui.meta
      // {
        description = "coding agent daemon with a terminal client";
      };
  }
