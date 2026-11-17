{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/view" = mkGleamPackage {dir = ./.;};
  };
}
