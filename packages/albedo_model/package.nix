{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."packages/albedo_model" = mkGleamPackage {dir = ./.;};
  };
}
