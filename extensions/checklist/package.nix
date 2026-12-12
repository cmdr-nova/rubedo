{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/checklist" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/albedo_plugins/checklist.py];
    };
  };
}
