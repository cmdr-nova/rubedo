{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/questions" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/albedo_plugins/questions.py];
    };
  };
}
