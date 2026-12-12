{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/honcho" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/albedo_plugins/honcho.py];
    };
  };
}
