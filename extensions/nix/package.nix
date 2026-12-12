{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/nix" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/albedo_plugins/nix];
    };
  };
}
