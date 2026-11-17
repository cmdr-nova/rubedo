{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/mail" = mkGleamPackage {dir = ./.;};
  };
}
