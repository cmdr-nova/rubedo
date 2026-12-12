{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/skills" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/albedo_plugins/skills.py];
    };
  };
}
