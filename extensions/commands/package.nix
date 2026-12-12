{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/commands" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/albedo_plugins/commands.py];
    };
  };
}
