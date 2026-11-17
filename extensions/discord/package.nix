{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/discord" = mkGleamPackage {dir = ./.;};
  };
}
