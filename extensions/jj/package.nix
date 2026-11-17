{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/jj" = mkGleamPackage {dir = ./.;};
  };
}
