{inputs, ...}: {
  perSystem = {
    config,
    pkgs,
    ...
  }: let
    chrome-headless-shell = pkgs.callPackage ./chrome-headless-shell.nix {};
    render = pkgs.callPackage ./render.nix {};
    usageCore = pkgs.callPackage ./usage-core.nix {src = inputs.usage-core;};
    tg = pkgs.callPackage "${inputs.tg}/nix/tg.nix" {};
    daemon = config.packages.albedo-daemon;
    web = pkgs.callPackage ./web.nix {};
    photon = pkgs.callPackage ./photon.nix {};
    tui = pkgs.callPackage ./tui.nix {inherit daemon;};
    albedo = pkgs.callPackage ./albedo.nix {
      inherit tui daemon web render usageCore photon;
      server = config.packages.albedo-server;
    };
  in {
    packages =
      {
        inherit chrome-headless-shell render usageCore albedo tg daemon;
        albedo-client = tui;
        albedo-server = pkgs.symlinkJoin {
          name = "albedo-server-${daemon.version}";
          paths = [daemon];
          nativeBuildInputs = [pkgs.makeBinaryWrapper];
          postBuild = ''
            makeBinaryWrapper ${tui}/libexec/albedo/albedo-server $out/bin/albedo-server \
              --set-default ALBEDO_DAEMON ${daemon}/bin/albedo-daemon
          '';
          meta = daemon.meta // {mainProgram = "albedo-server";};
        };
        albedo-photon = photon;
        albedo-web = web;
        default = albedo;
      }
      // pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isDarwin {
        albedo-app = pkgs.callPackage ./albedo-app.nix {inherit albedo;};
      };
  };
}
