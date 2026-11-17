{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/browser" = mkGleamPackage {dir = ./.;};
  };
}
