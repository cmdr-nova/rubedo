{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/commands" = mkGleamPackage {dir = ./.;};
  };
}
