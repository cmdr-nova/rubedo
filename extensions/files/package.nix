{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/files" = mkGleamPackage {dir = ./.;};
  };
}
