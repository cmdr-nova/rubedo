{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/direnv" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/albedo_plugins/direnv.py];
    };
  };
}
