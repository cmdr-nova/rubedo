{inputs, ...}: {
  perSystem = {
    pkgs,
    beamPackages,
    gleam,
    ...
  }: let
    chrome-headless-shell = pkgs.callPackage ./chrome-headless-shell.nix {};
    render = pkgs.callPackage ./render.nix {};
    usageCore = pkgs.callPackage ./usage-core.nix {src = inputs.usage-core;};
    tg = pkgs.callPackage "${inputs.tg}/nix/tg.nix" {};
    daemon = pkgs.callPackage ./daemon.nix {
      inherit beamPackages gleam chrome-headless-shell render usageCore;
    };
    web = pkgs.callPackage ./web.nix {};
    tui = pkgs.callPackage ./tui.nix {inherit daemon;};
    albedo = pkgs.callPackage ./albedo.nix {
      inherit tui daemon web render usageCore;
    };
    # One package and check per directory under packages/. Imported rather
    # than called: callPackage would add `override` beside the derivations.
    workspace = import ./workspace.nix {
      inherit (pkgs) lib stdenv callPackage;
      inherit beamPackages gleam;
    };
  in {
    checks = workspace;
    packages =
      {
        inherit chrome-headless-shell render usageCore albedo tg;
        albedo-lint = pkgs.callPackage ./albedo-lint.nix {
          inherit beamPackages gleam;
          # Not `../../tools/lint`: that copies the directory to a store path of its own,
          # which `nix flake check --no-build` does not create, so it fails on new content.
          src = inputs.self + "/tools/lint";
        };
        albedo-client = tui;
        albedo-server = daemon;
        albedo-web = web;
        inherit daemon;
        default = albedo;
      }
      // workspace;
  };
}
