{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/mbx" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/bindings/execution/albedo_plugins/mbx.py];
    };
  };
}
