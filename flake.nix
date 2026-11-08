{
  description = "albedo coding agent and terminal client";

  inputs = {
    # nixos-unstable, not nixpkgs-unstable: that channel lags by days, and while
    # it still shipped Gleam 1.18 every CI run compiled Gleam 1.19 from source.
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-parts.url = "github:hercules-ci/flake-parts";
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Pinned Zig usage CLI consumed by the daemon as a non-flake archive.
    # Spelled as attributes: Lix reads a bare URL's query string as fetcher
    # attributes and refuses `format`.
    usage-core = {
      type = "file";
      url = "https://api.next.tangled.org/xrpc/org.tangled.temp.git.getArchive?repo=did%3Aplc%3A2lf7buutfnfcucljnmaypf7u&ref=3951be3&format=tar.gz&prefix=provide-usage-main";
      flake = false;
    };

    # tg, the Tangled CLI, for the dev shell.
    # A source input built with its own nix/tg.nix: its flake would bring
    # uv2nix and git-hooks into this lock for one Go binary.
    tg = {
      url = "git+https://tangled.org/aly.codes/tg";
      flake = false;
    };
  };

  outputs = inputs @ {flake-parts, ...}:
    flake-parts.lib.mkFlake {inherit inputs;} {
      systems = [
        "aarch64-darwin"
        "aarch64-linux"
        "x86_64-linux"
      ];

      imports = [
        ./nix
        inputs.treefmt-nix.flakeModule
      ];
    };
}
