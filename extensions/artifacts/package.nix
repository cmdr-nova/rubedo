{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/artifacts" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/bindings/session/albedo_plugins/artifacts.py ../../apps/albedo/priv/artifacts];
    };
  };
}
