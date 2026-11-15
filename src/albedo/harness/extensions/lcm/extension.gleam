//// Installation, settings and migration for coding-lcm.

import albedo/harness/compaction
import albedo/harness/extensions/lcm/core
import albedo/harness/extensions/lcm/graph
import albedo/harness/sdk/extension as harness_extension
import albedo/harness/sdk/settings
import albedo/harness/sdk/store
import gleam/dynamic/decode
import gleam/list
import gleam/result
import sqlight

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
      harness_extension.MigrationPlugin(harness_extension.DataMigration(
        "coding_lcm_name",
        rename_former,
      )),
    ],
    harness_extension.storage_initialise(graph.initialise),
    tables: graph.tables,
    reads: [],
  )
}

/// Sessions, the global default, and the settings section that still name
/// `lcm` take the new name. Idempotent: once renamed, nothing matches.
fn rename_former(ledger: store.Store, _backup: String) -> Result(Int, String) {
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
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use renamed <- result.try(store.rows(
        db,
        "UPDATE OR IGNORE session_extensions SET name=?2 WHERE name=?1 RETURNING session",
        [sqlight.text(core.former_name), sqlight.text(core.name)],
        decode.field(0, decode.string, decode.success),
      ))
      // A session that already chose the new name keeps its own choice.
      use _ <- result.try(
        store.run(db, "DELETE FROM session_extensions WHERE name=?", [
          sqlight.text(core.former_name),
        ]),
      )
      Ok(list.length(renamed))
    })
  })
}
