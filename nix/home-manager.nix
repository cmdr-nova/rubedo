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
        albedoPackages = withSystem pkgs.stdenv.hostPlatform.system ({config, ...}: config.packages);
      })
    ];
  };

  perSystem = {pkgs, ...}: {
    checks.home-manager = import ./home-manager/check.nix {inherit inputs self pkgs;};
  };
}
