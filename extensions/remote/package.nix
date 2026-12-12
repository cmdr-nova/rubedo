{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/remote" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/albedo_plugins/remote.py ../../python/albedo_file_values.py];
    };
  };
}
