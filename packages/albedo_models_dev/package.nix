{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."packages/albedo_models_dev" = mkGleamPackage {dir = ./.;};
  };
}
