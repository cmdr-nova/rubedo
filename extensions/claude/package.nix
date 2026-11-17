{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/claude" = mkGleamPackage {dir = ./.;};
  };
}
