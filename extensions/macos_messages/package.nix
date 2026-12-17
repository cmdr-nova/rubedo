{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/macos_messages" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/bindings/services/albedo_plugins/macos_messages.py ../../python/runtime/process/albedo_macos_messages.py];
    };
  };
}
