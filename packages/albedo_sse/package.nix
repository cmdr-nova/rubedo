{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."packages/albedo_sse" = mkGleamPackage {dir = ./.;};
  };
}
