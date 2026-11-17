{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."packages/albedo_web" = mkGleamPackage {dir = ./.;};
  };
}
