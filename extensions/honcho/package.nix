{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/honcho" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/bindings/services/albedo_plugins/honcho.py];
    };
  };
}
