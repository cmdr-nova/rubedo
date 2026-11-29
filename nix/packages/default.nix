{inputs, ...}: {
  perSystem = {
    config,
    pkgs,
    ...
  }: let
    chrome-headless-shell = pkgs.callPackage ./chrome-headless-shell.nix {};
    render = pkgs.callPackage ./render.nix {};
    irohWeb = pkgs.callPackage ./iroh.nix {browser = true;};
    usageCore = pkgs.callPackage ./usage-core.nix {src = inputs.usage-core;};
    tg = pkgs.callPackage "${inputs.tg}/nix/tg.nix" {};
    daemon = config.packages.albedo-daemon;
    web = pkgs.callPackage ./web.nix {inherit irohWeb;};
    photon = pkgs.callPackage ./photon.nix {};
    mkTui = daemon: pkgs.callPackage ./tui.nix {inherit daemon;};
    tui = mkTui daemon;
    mkServer = daemon: tui:
      pkgs.symlinkJoin {
        name = "albedo-server-${daemon.version}";
        paths = [daemon];
        nativeBuildInputs = [pkgs.makeBinaryWrapper];
        postBuild = ''
          makeBinaryWrapper ${tui}/libexec/albedo/albedo-server $out/bin/albedo-server \
            --set-default ALBEDO_DAEMON ${daemon}/bin/albedo-daemon
        '';
        meta = daemon.meta // {mainProgram = "albedo-server";};
      };
    albedo = pkgs.callPackage ./albedo.nix {
      inherit mkTui web render usageCore photon mkServer;
      baseDaemon = daemon;
      inherit (daemon) extensions;
    };
  in {
    packages =
      {
        inherit chrome-headless-shell render usageCore albedo tg daemon;
        albedo-client = tui;
        albedo-server = mkServer daemon tui;
        albedo-photon = photon;
        albedo-web = web;
        default = albedo;
      }
      // pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isDarwin {
        albedo-app = pkgs.callPackage ./albedo-app.nix {inherit albedo;};
      };
  };
}
