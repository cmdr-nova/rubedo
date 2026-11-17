{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/lcm" = mkGleamPackage {dir = ./.;};
  };
}
