{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/rolling" = mkGleamPackage {dir = ./.;};
  };
}
