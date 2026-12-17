{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/discord" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/bindings/services/albedo_plugins/discord.py ../../python/bindings/session/albedo_plugins/questions.py ../../python/runtime/services/albedo_ws.py ../../python/runtime/services/albedo_proxy.py ../../python/runtime/services/albedo_discord.py ../../python/runtime/services/albedo_proxy_http.py];
    };
  };
}
