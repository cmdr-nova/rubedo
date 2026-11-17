{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/agents" = mkGleamPackage {dir = ./.;};
  };
}
