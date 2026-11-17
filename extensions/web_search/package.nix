{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/web_search" = mkGleamPackage {dir = ./.;};
  };
}
