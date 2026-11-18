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
    daemon = config.packages.albedo-server;
    web = pkgs.callPackage ./web.nix {};
    photon = pkgs.callPackage ./photon.nix {};
    tui = pkgs.callPackage ./tui.nix {inherit daemon;};
    albedo = pkgs.callPackage ./albedo.nix {
      inherit tui daemon web render usageCore photon;
    };
  in {
    packages = {
      inherit chrome-headless-shell render usageCore albedo tg;
      albedo-client = tui;
      albedo-photon = photon;
      albedo-web = web;
      inherit daemon;
      default = albedo;
    };
  };
}
