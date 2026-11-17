{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."packages/albedo_image" = mkGleamPackage {dir = ./.;};
  };
}
