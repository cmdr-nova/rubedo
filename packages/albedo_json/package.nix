{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."packages/albedo_json" = mkGleamPackage {dir = ./.;};
  };
}
