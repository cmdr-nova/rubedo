{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/hooks" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/albedo_plugins/hooks.py ../../python/albedo_plugins/hooks_state.py ../../python/albedo_plugins/hooks_runtime.py ../../python/albedo_hook_command.py];
    };
  };
}
