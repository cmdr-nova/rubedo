{
  perSystem = {
    mkGleamPackage,
    pkgs,
    beamPackages,
    gleam,
    gleamRebar3,
    config,
    ...
  }: {
    gleamProjects."apps/albedo" = mkGleamPackage {
      dir = ./.;
      name = "albedo-server";
      check = false;
      package = pkgs.callPackage ./shipment.nix {
        inherit beamPackages gleam;
        kernelPython = config.packages.albedo-kernel-python;
        photon = config.packages.albedo-photon;
        rebar3 = gleamRebar3;
        inherit (config.packages) chrome-headless-shell render usageCore;
      };
    };
  };
}
