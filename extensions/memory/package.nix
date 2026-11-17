{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/memory" = mkGleamPackage {dir = ./.;};
  };
}
