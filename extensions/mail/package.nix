{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/mail" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/albedo_plugins/mail.py];
    };
  };
}
