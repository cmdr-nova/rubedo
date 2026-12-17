{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/skills" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/bindings/session/albedo_plugins/skills.py];
    };
  };
}
