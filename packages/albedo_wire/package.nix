{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."packages/albedo_wire" = mkGleamPackage {dir = ./.;};
  };
}
