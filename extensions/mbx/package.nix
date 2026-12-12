{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/mbx" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/albedo_plugins/mbx.py];
    };
  };
}
