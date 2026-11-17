{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/warm" = mkGleamPackage {dir = ./.;};
  };
}
