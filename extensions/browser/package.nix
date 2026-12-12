{
  perSystem = {
    config,
    mkGleamPackage,
    ...
  }: {
    gleamProjects."extensions/browser" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/albedo_plugins/browser ../../python/albedo_ws.py ../../python/albedo_proxy.py ../../python/albedo_browser_view.py];
      runtime.bin = [config.packages.chrome-headless-shell];
    };
  };
}
