{
  perSystem = {
    mkGleamPackage,
    pkgs,
    beamPackages,
    gleam,
    workspaceLibraries,
    config,
    ...
  }: let
    bundled = pkgs.lib.filterAttrs (path: _: pkgs.lib.hasPrefix "extensions/" path) config.gleamProjects;
  in {
    gleamProjects."apps/albedo" = mkGleamPackage {
      dir = ./.;
      name = "albedo-daemon";
      check = false;
      package = pkgs.callPackage ./shipment.nix {
        inherit beamPackages gleam;
        kernelPython = config.packages.albedo-kernel-python;
        photonPython = config.packages.albedo-photon-python;
        iroh = pkgs.callPackage ../../nix/packages/iroh.nix {};
        inherit workspaceLibraries;
        hex = config.packages.workspace-hex;
        extensions = pkgs.lib.mapAttrsToList (_: project: project.package) bundled;
        pythonPlugins = pkgs.lib.mapAttrs' (_: project: pkgs.lib.nameValuePair project.name project.pythonPlugins) bundled;
        inherit (config.packages) chrome-headless-shell render usageCore;
      };
    };
  };
}
