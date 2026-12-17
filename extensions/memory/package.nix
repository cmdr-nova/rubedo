{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/memory" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/bindings/session/albedo_plugins/memory.py ../../python/runtime/wire/albedo_file_values.py];
    };
  };
}
