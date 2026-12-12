{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/files" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/albedo_plugins/files.py ../../python/albedo_file_values.py];
    };
  };
}
