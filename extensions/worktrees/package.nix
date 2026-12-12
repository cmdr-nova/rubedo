{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/worktrees" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/albedo_plugins/worktrees.py ../../python/albedo_worktree.py];
    };
  };
}
