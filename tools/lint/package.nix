{
  perSystem = {
    mkGleamPackage,
    pkgs,
    beamPackages,
    gleam,
    ...
  }: let
    name = "albedo-lint";
  in {
    gleamProjects."tools/lint" = mkGleamPackage {
      dir = ./.;
      inherit name;
      package = (pkgs.callPackage ../../nix/lib/gleam-tool-shipment.nix {inherit beamPackages gleam;}) {
        dir = ./.;
        pname = name;
        meta = {
          description = "Gleam linter for development checks (glinter with albedo's own rules, tools/lint)";
          license = pkgs.lib.licenses.mit;
          platforms = pkgs.lib.platforms.unix;
        };
      };
    };
  };
}
