{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."packages/albedo_opencode" = mkGleamPackage {dir = ./.;};
  };
}
