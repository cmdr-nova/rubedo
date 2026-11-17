# Albedo formatter dependencies

The formatter package pins Prettier and its Svelte plugin for the repository
formatter.

- [`package.json`](package.json) and [`package-lock.json`](package-lock.json)
  define the npm dependency set. This component has no application entrypoint.
- The [Nix package](../../nix/packages/format.nix) exports a `prettier`
  executable with the Svelte plugin loaded.
- [`nix/treefmt.nix`](../../nix/treefmt.nix) selects files and formatting
  options. `nix fmt` runs it from the repository root.

See [the contributing reference](../../robot-docs/contributing.md).
