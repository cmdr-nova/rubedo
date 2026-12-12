{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/lcm" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/albedo_plugins/lcm.py];
    };
  };
}
