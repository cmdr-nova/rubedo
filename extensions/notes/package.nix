{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/notes" = mkGleamPackage {dir = ./.;};
  };
}
