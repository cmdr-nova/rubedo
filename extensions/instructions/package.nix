{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/instructions" = mkGleamPackage {dir = ./.;};
  };
}
