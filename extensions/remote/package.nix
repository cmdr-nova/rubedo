{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/remote" = mkGleamPackage {dir = ./.;};
  };
}
