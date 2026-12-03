# Albedo formatter dependencies

The formatter package pins Prettier and its Svelte plugin for the repository
formatter. This component has no application entrypoint. These files wire the
formatter:

- [`package.json`](package.json) and [`package-lock.json`](package-lock.json)
  define the npm dependency set.
- [The Nix package](../../nix/packages/format.nix) exports a `prettier`
  executable with the Svelte plugin loaded.
- [`nix/treefmt.nix`](../../nix/treefmt.nix) selects the files and formatting
  options used when `nix fmt` runs from the repository root.

See [the contributing reference](../../robot-docs/contributing.md).
