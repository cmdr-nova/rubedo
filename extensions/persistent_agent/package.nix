{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/persistent_agent" = mkGleamPackage {dir = ./.;};
  };
}
