{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/artifacts" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/albedo_plugins/artifacts.py ../../apps/albedo/priv/artifacts];
    };
  };
}
