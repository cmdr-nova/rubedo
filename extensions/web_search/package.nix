{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/web_search" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/bindings/services/albedo_plugins/web_search.py];
    };
  };
}
