{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/run" = mkGleamPackage {
      dir = ./.;
      runtime.files = [
        ../../python/bindings/execution/albedo_plugins/run.py
        ../../python/bindings/execution/albedo_plugins/run_process.py
        ../../python/bindings/execution/albedo_plugins/run_shell.py
        ../../python/bindings/execution/albedo_plugins/run_shims.py
      ];
    };
  };
}
