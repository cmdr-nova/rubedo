{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/opencode_zen" = mkGleamPackage {dir = ./.;};
  };
}
