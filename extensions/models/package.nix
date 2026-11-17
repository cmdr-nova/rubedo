{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/models" = mkGleamPackage {dir = ./.;};
  };
}
