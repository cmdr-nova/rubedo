{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/remote" = mkGleamPackage {
      dir = ./.;
      runtime.files = [
        ../../python/albedo_plugins/remote.py
        ../../python/albedo_plugins/remote_commands.py
        ../../python/albedo_plugins/remote_errors.py
        ../../python/albedo_plugins/remote_ref.py
        ../../python/albedo_file_values.py
      ];
    };
  };
}
