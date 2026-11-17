{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/opencode_go" = mkGleamPackage {dir = ./.;};
  };
}
