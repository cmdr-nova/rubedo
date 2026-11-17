{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."packages/albedo_process" = mkGleamPackage {dir = ./.;};
  };
}
