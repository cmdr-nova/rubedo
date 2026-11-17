{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."packages/albedo_lcm" = mkGleamPackage {dir = ./.;};
  };
}
