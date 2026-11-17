{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."packages/albedo_protect" = mkGleamPackage {dir = ./.;};
  };
}
