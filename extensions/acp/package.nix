{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/acp" = mkGleamPackage {dir = ./.;};
  };
}
