{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/skills" = mkGleamPackage {dir = ./.;};
  };
}
