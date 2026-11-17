{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/proxy" = mkGleamPackage {dir = ./.;};
  };
}
