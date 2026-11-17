{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."packages/albedo_sdk" = mkGleamPackage {dir = ./.;};
  };
}
