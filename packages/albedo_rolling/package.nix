{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."packages/albedo_rolling" = mkGleamPackage {dir = ./.;};
  };
}
