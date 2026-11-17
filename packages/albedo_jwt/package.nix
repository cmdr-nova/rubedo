{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."packages/albedo_jwt" = mkGleamPackage {dir = ./.;};
  };
}
