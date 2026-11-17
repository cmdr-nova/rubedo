{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/schedule" = mkGleamPackage {dir = ./.;};
  };
}
