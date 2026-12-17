{
  perSystem = {
    config,
    mkGleamPackage,
    ...
  }: {
    gleamProjects."extensions/photon" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/bindings/services/albedo_plugins/photon.py ../../python/runtime/services/albedo_photon.py ../../python/runtime/services/photon];
      runtime.env.ALBEDO_PHOTON_DEPS = "${config.packages.albedo-photon-python}/lib/python3.15/site-packages";
    };
  };
}
