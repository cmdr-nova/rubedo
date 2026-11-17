{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."packages/albedo_env" = mkGleamPackage {dir = ./.;};
  };
}
