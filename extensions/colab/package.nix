{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/colab" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/albedo_plugins/colab.py ../../python/albedo_ws.py ../../python/albedo_proxy.py ../../python/albedo_proxy_http.py];
    };
  };
}
