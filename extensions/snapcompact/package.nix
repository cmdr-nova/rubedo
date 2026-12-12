{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/snapcompact" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/albedo_plugins/transcript.py];
    };
  };
}
