{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/links" = mkGleamPackage {dir = ./.;};
  };
}
