{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/commands" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/bindings/session/albedo_plugins/commands.py];
    };
  };
}
