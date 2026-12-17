{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/lcm" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/bindings/session/albedo_plugins/lcm.py];
    };
  };
}
