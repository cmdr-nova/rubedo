{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/paperclips" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/bindings/session/albedo_plugins/paperclips.py];
    };
  };
}
