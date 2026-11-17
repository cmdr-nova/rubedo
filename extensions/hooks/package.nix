{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/hooks" = mkGleamPackage {dir = ./.;};
  };
}
