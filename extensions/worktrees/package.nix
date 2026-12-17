{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/worktrees" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/bindings/session/albedo_plugins/worktrees.py ../../python/runtime/process/albedo_worktree.py];
    };
  };
}
