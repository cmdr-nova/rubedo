{inputs, ...}: {
  imports = [
    ./lib
    ./devShells.nix
    ./packages
    ./treefmt.nix
    ./home-manager.nix
  ];

  perSystem = {
    pkgs,
    system,
    ...
  }: let
    gomod2nixPkgs = inputs.gomod2nix.legacyPackages.${system};
  in {
    # OTP 29 provides streaming zstd; avoid an overlay that rebuilds Gleam.
    _module.args.beamPackages = pkgs.beam.packages.erlang_29;

    _module.args.gleam = pkgs.gleam;
    _module.args.buildGoApplication = gomod2nixPkgs.buildGoApplication;
    _module.args.gomod2nix = gomod2nixPkgs.gomod2nix.override {go = pkgs.go_1_27;};
  };
}
