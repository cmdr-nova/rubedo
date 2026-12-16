{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/cua" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/albedo_plugins/cua.py ../../python/albedo_plugins/cua_context.py ../../python/albedo_plugins/cua_spaces.py ../../python/albedo_ws.py ../../python/albedo_proxy.py];
    };
  };
}
