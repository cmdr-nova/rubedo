{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/checklist" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/bindings/session/albedo_plugins/checklist.py];
    };
  };
}
