import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  extension.python_module(
    "nix",
    "Adapt Nix flake commands for jj workspaces and cache development shells.",
    "nix",
    "For run() jobs, nix reads a flake in a jj workspace without .git from its commit to avoid copying the whole checkout. Supported nix develop -c commands reuse a cached dev shell. Pass env={\"ALBEDO_PLAIN_NIX\": \"1\"} to use plain nix.",
    ["run"],
  )
}
