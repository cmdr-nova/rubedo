{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/hooks" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/bindings/execution/albedo_plugins/hooks.py ../../python/bindings/execution/albedo_plugins/hooks_state.py ../../python/bindings/execution/albedo_plugins/hooks_runtime.py ../../python/runtime/process/albedo_hook_command.py];
    };
  };
}
