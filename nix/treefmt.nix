_: {
  perSystem = {
    gleam,
    pkgs,
    ...
  }: {
    # Keep upstream sources and byte-sensitive build fixtures intact.
    treefmt.config.settings.global.excludes = [
      "vendor/**"
      "cli/third_party/**"
      "apps/albedo/priv/linguist/**"
      "apps/albedo/test/fixtures/build-digest/**"
    ];
    treefmt.config.settings.formatter.go-mod = {
      command = pkgs.writeShellApplication {
        name = "format-go-mod";
        runtimeInputs = [pkgs.go pkgs.coreutils];
        text = ''
          format_tmp=$(mktemp -d)
          trap 'rm -rf "$format_tmp"' EXIT
          for file in "$@"; do
            cp "$file" "$format_tmp/go.mod"
            GOTOOLCHAIN=local go mod edit -fmt "$format_tmp/go.mod"
            if ! cmp -s "$file" "$format_tmp/go.mod"; then
              cp "$format_tmp/go.mod" "$file"
            fi
          done
        '';
      };
      includes = ["go.mod" "**/go.mod"];
    };
    treefmt.config.settings.formatter.goimports.options = [
      "-local"
      "albedo/cli"
    ];
    treefmt.config.programs = {
      alejandra.enable = true;
      clang-format.enable = true;
      deadnix.enable = true;
      erlfmt.enable = true;
      gleam = {
        enable = true;
        package = gleam;
      };
      gofumpt = {
        enable = true;
        extra = true;
        excludes = ["*.gen.go"];
        priority = 2;
      };
      goimports = {
        enable = true;
        excludes = ["*.gen.go"];
        priority = 1;
      };
      prettier = {
        enable = true;
        package = pkgs.callPackage ./packages/format.nix {
          src = pkgs.lib.fileset.toSource {
            root = ../tools/format;
            fileset = pkgs.lib.fileset.unions [
              ../tools/format/package.json
              ../tools/format/package-lock.json
            ];
          };
        };
        includes = [
          "*.css"
          "*.html"
          "*.js"
          "*.json"
          "*.md"
          "*.mjs"
          "*.svelte"
          "*.ts"
          "*.yaml"
          "*.yml"
        ];
        excludes = [
          "**/package-lock.json"
          "web/src/lib/api.gen.d.ts"
          # This template becomes YAML only after placeholder substitution.
          "release/packages/nfpm.yaml"
        ];
        settings = {
          overrides = [
            {
              files = "*.md";
              options.embeddedLanguageFormatting = "off";
            }
          ];
          proseWrap = "always";
          singleQuote = true;
          trailingComma = "all";
        };
      };
      ruff-check.enable = true;
      ruff-format.enable = true;
      rustfmt.enable = true;
      shellcheck.enable = true;
      shfmt = {
        enable = true;
        indent_size = 2;
      };
      statix.enable = true;
      taplo = {
        enable = true;
        excludes = ["manifest.toml" "**/manifest.toml" "gomod2nix.toml" "**/gomod2nix.toml"];
      };
      xmllint = {
        enable = true;
        excludes = ["web/src/lib/settings/icons/**"];
      };
    };
  };
}
