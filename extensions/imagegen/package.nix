{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/imagegen" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/bindings/services/albedo_plugins/imagegen.py ../../apps/albedo/priv/skills/imagegen];
    };
  };
}
