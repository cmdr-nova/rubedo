{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/run" = mkGleamPackage {dir = ./.;};
  };
}
