{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/web_search" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/albedo_plugins/web_search.py];
    };
  };
}
