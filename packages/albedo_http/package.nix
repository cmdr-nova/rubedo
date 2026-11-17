{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."packages/albedo_http" = mkGleamPackage {dir = ./.;};
  };
}
