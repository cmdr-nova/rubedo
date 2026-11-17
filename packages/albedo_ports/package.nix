{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."packages/albedo_ports" = mkGleamPackage {dir = ./.;};
  };
}
