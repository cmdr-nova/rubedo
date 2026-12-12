{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/view" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/albedo_plugins/view.py];
    };
  };
}
