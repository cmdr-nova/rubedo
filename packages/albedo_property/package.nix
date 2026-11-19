{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."packages/albedo_property" = mkGleamPackage {dir = ./.;};
  };
}
