//// Installation, settings and migration for coding-lcm.

import albedo/harness/extensions/lcm/core
import albedo/harness/extensions/lcm/graph
import albedo/harness/sdk/compaction
import albedo/harness/sdk/extension as harness_extension
import albedo/harness/sdk/migration
import albedo/harness/sdk/settings
import albedo/harness/sdk/storage
import gleam/result

pub fn configured_extension(
  config: core.Config,
) -> harness_extension.Extension {
  bundle(fn() { core.validate(config) })
}

pub fn extension() -> harness_extension.Extension {
  let bundled = bundle(fn() { settings.load_section(core.config_section()) })
  harness_extension.Extension(..bundled, plugins: [
    harness_extension.SettingsPlugin(
      settings.declaration(core.config_section()),
    ),
    ..bundled.plugins
  ])
}

fn bundle(
  resolve: fn() -> Result(core.Config, String),
) -> harness_extension.Extension {
  harness_extension.Extension(
    core.name,
    "Source-backed hierarchical summaries for coding work, with bounded history retrieval",
    ["lcm-memory"],
    [
      harness_extension.CompactionPlugin(compaction.Strategy(
        core.name,
        fn(context, history) {
          use config <- result.try(resolve())
          core.project(config, context, history)
        },
        fn(context, history) {
          use config <- result.try(resolve())
          core.compact(config, context, history)
        },
        True,
      )),
      harness_extension.CleanPlugin(graph.forget_session),
      // The graph's owner is lcm-memory, which this extension requires.
      harness_extension.FeaturePlugin(graph.owner()),
      // A build that still calls the extension `lcm` finds sessions and
      // settings naming one it does not have.
      harness_extension.MigrationPlugin(harness_extension.DataMigration(
        "coding_lcm_name",
        migration.Breaking,
        rename_former,
      )),
    ],
    harness_extension.storage_initialise(graph.initialise),
    tables: graph.tables,
    uses: [],
  )
}

/// Sessions, the global default, and the settings section that still name
/// `lcm` take the new name. Idempotent: once renamed, nothing matches.
fn rename_former(
  handle: storage.Storage,
  _backup: String,
) -> Result(Int, String) {
  let home = settings.home()
  use _ <- result.try(settings.rename_key(
    home,
    settings.Root,
    core.former_name,
    core.name,
  ))
  use _ <- result.try(settings.rename_key(
    home,
    settings.NamedSection("enabled"),
    core.former_name,
    core.name,
  ))
  harness_extension.rename_session_choices(handle, core.former_name, core.name)
}
