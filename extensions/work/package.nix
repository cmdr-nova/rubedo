{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/work" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/albedo_plugins/work.py];
    };
  };
}
