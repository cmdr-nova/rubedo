{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/questions" = mkGleamPackage {dir = ./.;};
  };
}
