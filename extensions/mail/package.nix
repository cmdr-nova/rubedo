{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/mail" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/bindings/services/albedo_plugins/mail.py];
    };
  };
}
