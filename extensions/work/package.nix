{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/work" = mkGleamPackage {dir = ./.;};
  };
}
