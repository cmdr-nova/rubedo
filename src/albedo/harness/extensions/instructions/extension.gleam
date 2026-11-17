//// Autoload project conventions and user preferences from common agent instruction files.

import albedo/harness/sdk/extension as harness_extension
import albedo_env
import gleam/result

/// Reads the user's home when a session composes, so the declaration holds no
/// environment value.
pub fn extension() -> harness_extension.Extension {
  extension_with(fn() { albedo_env.get("HOME") })
}

/// Explicit home keeps tests and embedders isolated from the process environment.
pub fn extension_at(home: String) -> harness_extension.Extension {
  extension_with(fn() { home })
}

/// The host finds, selects and reads the instruction files
/// (`Preparation.instructions`); this extension chooses the home whose
/// global files count and contributes what the host loaded.
fn extension_with(home: fn() -> String) -> harness_extension.Extension {
  harness_extension.Extension(
    "instructions",
    "Autoload AGENTS.md, CLAUDE.md, and Markdown instructions from project and user agent directories, then albedo's built-in ones.",
    [],
    [
      harness_extension.ManagedPlugin(fn(preparation) {
        use #(context, warnings) <- result.try(preparation.instructions(home()))
        Ok(
          harness_extension.Managed(
            ..harness_extension.empty(),
            context: context,
            warnings: warnings,
          ),
        )
      }),
    ],
    harness_extension.no_initialise,
    tables: [],
    uses: [],
  )
}
