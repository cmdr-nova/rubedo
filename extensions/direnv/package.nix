{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/direnv" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/bindings/execution/albedo_plugins/direnv.py];
    };
  };
}
