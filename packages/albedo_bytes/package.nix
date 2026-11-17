{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."packages/albedo_bytes" = mkGleamPackage {dir = ./.;};
  };
}
