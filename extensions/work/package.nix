{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/work" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/bindings/session/albedo_plugins/work.py];
    };
  };
}
