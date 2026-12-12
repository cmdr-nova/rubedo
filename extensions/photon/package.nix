{
  perSystem = {
    config,
    mkGleamPackage,
    ...
  }: {
    gleamProjects."extensions/photon" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/albedo_plugins/photon.py ../../python/albedo_photon.py ../../python/photon];
      runtime.env.ALBEDO_PHOTON_DEPS = "${config.packages.albedo-photon-python}/lib/python3.15/site-packages";
    };
  };
}
