{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/mbx" = mkGleamPackage {dir = ./.;};
  };
}
