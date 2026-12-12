{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/paperclips" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/albedo_plugins/paperclips.py];
    };
  };
}
