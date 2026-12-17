{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/questions" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/bindings/session/albedo_plugins/questions.py];
    };
  };
}
