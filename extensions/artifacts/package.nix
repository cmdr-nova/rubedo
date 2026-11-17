{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/artifacts" = mkGleamPackage {dir = ./.;};
  };
}
