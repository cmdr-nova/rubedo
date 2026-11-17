{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/git" = mkGleamPackage {dir = ./.;};
  };
}
