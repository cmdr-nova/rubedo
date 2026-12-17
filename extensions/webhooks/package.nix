{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/webhooks" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/bindings/services/albedo_plugins/webhooks.py];
    };
  };
}
