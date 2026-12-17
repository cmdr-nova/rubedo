{
  perSystem = {
    config,
    mkGleamPackage,
    ...
  }: {
    gleamProjects."extensions/browser" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/albedo_plugins/browser ../../python/runtime/services/albedo_ws.py ../../python/runtime/services/albedo_proxy.py ../../python/runtime/services/albedo_browser_view.py];
      runtime.bin = [config.packages.chrome-headless-shell];
    };
  };
}
