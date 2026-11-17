{
  perSystem = {
    mkGleamPackage,
    beamPackages,
    ...
  }: {
    gleamProjects."packages/albedo_sqlite" = mkGleamPackage {
      dir = ./.;
      rebarPlugins = [beamPackages.pc];
    };
  };
}
