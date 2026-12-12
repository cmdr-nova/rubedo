{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/nix" = mkGleamPackage {
      dir = ./.;
      pythonPlugins = [../../python/albedo_plugins/nix];
    };
  };
}
