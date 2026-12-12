{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/mbx" = mkGleamPackage {
      dir = ./.;
      pythonPlugins = [../../python/albedo_plugins/mbx.py];
    };
  };
}
