{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/macos_messages" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/albedo_plugins/macos_messages.py ../../python/albedo_macos_messages.py];
    };
  };
}
