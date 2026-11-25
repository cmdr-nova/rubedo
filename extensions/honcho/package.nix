{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/honcho" = mkGleamPackage {dir = ./.;};
  };
}
