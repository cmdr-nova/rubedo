{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/webhooks" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/albedo_plugins/webhooks.py];
    };
  };
}
