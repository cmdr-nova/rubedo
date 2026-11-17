{
  imports = [
    ./lib
    ./devShells.nix
    ./packages
    ./treefmt.nix
    ./home-manager.nix
  ];

  perSystem = {pkgs, ...}: {
    # OTP 29 provides streaming zstd; avoid an overlay that rebuilds Gleam.
    _module.args.beamPackages = pkgs.beam.packages.erlang_29;

    _module.args.gleam = pkgs.gleam;
  };
}
