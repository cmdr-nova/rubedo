//// Autoload project conventions and user preferences from common agent instruction files.

import albedo/harness/instruction_files
import albedo/harness/sdk/extension as harness_extension
import gleam/result

/// Reads the user's home when a session composes, so the declaration holds no
/// environment value.
pub fn extension() -> harness_extension.Extension {
  extension_with(instruction_files.home)
}

/// Explicit home keeps tests and embedders isolated from the process environment.
pub fn extension_at(home: String) -> harness_extension.Extension {
  extension_with(fn() { home })
}

fn extension_with(home: fn() -> String) -> harness_extension.Extension {
  harness_extension.Extension(
    "instructions",
    "Autoload AGENTS.md, CLAUDE.md, and Markdown instructions from project and user agent directories, then albedo's built-in ones.",
    [],
    [
      harness_extension.ManagedPlugin(fn(preparation) {
        use #(context, warnings) <- result.try(
          instruction_files.load_selected(preparation.workspace, home(), #(
            preparation.storage,
            preparation.session,
          )),
        )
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
