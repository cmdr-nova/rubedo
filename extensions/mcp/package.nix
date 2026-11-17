{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/mcp" = mkGleamPackage {dir = ./.;};
  };
}
