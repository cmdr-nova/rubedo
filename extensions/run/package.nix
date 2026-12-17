{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/run" = mkGleamPackage {
      dir = ./.;
      runtime.files = [
        ../../python/albedo_plugins/run.py
        ../../python/albedo_plugins/run_process.py
        ../../python/albedo_plugins/run_shell.py
        ../../python/albedo_plugins/run_shims.py
      ];
    };
  };
}
