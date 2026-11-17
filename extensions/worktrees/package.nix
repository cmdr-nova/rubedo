{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/worktrees" = mkGleamPackage {dir = ./.;};
  };
}
