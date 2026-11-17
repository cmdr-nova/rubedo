{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."packages/albedo_clock" = mkGleamPackage {dir = ./.;};
  };
}
