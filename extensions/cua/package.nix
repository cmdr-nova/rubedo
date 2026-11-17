{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/cua" = mkGleamPackage {dir = ./.;};
  };
}
