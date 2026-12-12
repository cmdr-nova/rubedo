{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/memory" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/albedo_plugins/memory.py ../../python/albedo_file_values.py];
    };
  };
}
