{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/antigravity" = mkGleamPackage {dir = ./.;};
  };
}
