{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/direnv" = mkGleamPackage {
      dir = ./.;
      pythonPlugins = [../../python/albedo_plugins/direnv.py];
    };
  };
}
