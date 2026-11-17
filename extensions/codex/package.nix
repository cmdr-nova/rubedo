{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/codex" = mkGleamPackage {dir = ./.;};
  };
}
