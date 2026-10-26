_: {
  perSystem = {gleam, ...}: {
    # Vendored packages stay as upstream wrote them, so patches reapply cleanly.
    treefmt.config.settings.global.excludes = ["vendor/*"];
    treefmt.config.programs = {
      alejandra.enable = true;
      deadnix.enable = true;
      gleam = {
        enable = true;
        package = gleam;
      };
      gofmt.enable = true;
      ruff-check.enable = true;
      ruff-format.enable = true;
      shfmt.enable = true;
      statix.enable = true;
    };
  };
}
