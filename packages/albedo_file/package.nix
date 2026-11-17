{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."packages/albedo_file" = mkGleamPackage {dir = ./.;};
  };
}
