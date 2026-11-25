{
  perSystem = {
    mkGleamPackage,
    pkgs,
    beamPackages,
    gleam,
    gleamRebar3,
    ...
  }: let
    name = "albedo-marmot";
  in {
    gleamProjects."tools/marmot" = mkGleamPackage {
      dir = ./.;
      inherit name;
      rebarPlugins = [beamPackages.pc];
      package = (pkgs.callPackage ../../nix/lib/gleam-tool-shipment.nix {inherit beamPackages gleam;}) {
        dir = ./.;
        pname = name;
        rebar3 = gleamRebar3;
        dependencyPatch = {
          package = "marmot";
          file = ./albedo-output.patch;
        };
        runtimeInputs = [gleam];
      };
    };
  };
}
