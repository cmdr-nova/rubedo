{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/snapcompact" = mkGleamPackage {dir = ./.;};
  };
}
