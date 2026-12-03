# Nix builds and development tools

The Nix configuration defines the flake's packages, checks, development shell,
formatter, and Home Manager integration. These files define each output:

- [`default.nix`](default.nix) imports the modules used by the root
  [flake](../flake.nix).
- [`packages/default.nix`](packages/default.nix) assembles package outputs.
- [`lib/mkGleamPackage.nix`](lib/mkGleamPackage.nix) declares colocated Gleam
  projects.
- [`lib/workspace.nix`](lib/workspace.nix) builds dependency libraries and
  checks for colocated Gleam projects.
- [`devShells.nix`](devShells.nix) supplies `nix develop`.
- [`treefmt.nix`](treefmt.nix) configures `nix fmt`.
- [`home-manager/module.nix`](home-manager/module.nix) defines the user
  configuration module documented in the
  [Home Manager guide](../docs/home-manager.md).

See [the workspace packages reference](../robot-docs/workspace-packages.md).
