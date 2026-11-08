{
  inputs,
  self,
  withSystem,
  ...
}: {
  imports = [inputs.home-manager.flakeModules.home-manager];

  flake.homeModules.default = {pkgs, ...}: {
    imports = [
      (import ./home-manager/module.nix {
        albedoPackage = withSystem pkgs.stdenv.hostPlatform.system ({config, ...}: config.packages.albedo);
      })
    ];
  };

  perSystem = {pkgs, ...}: {
    checks.home-manager = import ./home-manager/check.nix {inherit inputs self pkgs;};
  };
}
