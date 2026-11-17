{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/exa" = mkGleamPackage {dir = ./.;};
  };
}
