{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/vertex" = mkGleamPackage {dir = ./.;};
  };
}
