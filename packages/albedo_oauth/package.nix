{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."packages/albedo_oauth" = mkGleamPackage {dir = ./.;};
  };
}
