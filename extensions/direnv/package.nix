{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/direnv" = mkGleamPackage {dir = ./.;};
  };
}
