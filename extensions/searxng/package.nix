{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/searxng" = mkGleamPackage {dir = ./.;};
  };
}
