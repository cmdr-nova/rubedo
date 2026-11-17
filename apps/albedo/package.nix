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
        rebar3 = gleamRebar3;
        inherit (config.packages) chrome-headless-shell render usageCore;
      };
    };
  };
}
