{
  perSystem = {
    mkGleamPackage,
    pkgs,
    beamPackages,
    gleam,
    ...
  }: {
    gleamProjects."tools/lint" = mkGleamPackage {
      dir = ./.;
      name = "albedo-lint";
      package = pkgs.callPackage ./shipment.nix {
        inherit beamPackages gleam;
        src = ./.;
      };
    };
  };
}
