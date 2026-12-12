{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/discord" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/albedo_plugins/discord.py ../../python/albedo_plugins/questions.py ../../python/albedo_ws.py ../../python/albedo_proxy.py ../../python/albedo_discord.py ../../python/albedo_proxy_http.py];
    };
  };
}
