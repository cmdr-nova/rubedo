{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/cua" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/albedo_plugins/cua ../../python/albedo_plugins/cua_context.py ../../python/albedo_plugins/cua_spaces.py ../../python/runtime/services/albedo_ws.py ../../python/runtime/services/albedo_proxy.py];
    };
  };
}
