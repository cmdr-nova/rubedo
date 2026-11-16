//// Installation and lifecycle hooks for the rolling compaction strategy.

import albedo/harness/extensions/rolling/migrations/observation
import albedo/harness/extensions/rolling/strategy as rolling
import albedo/harness/extensions/rolling/transfer
import albedo/harness/sdk/compaction
import albedo/harness/sdk/extension
import albedo/harness/sdk/migration
import albedo/harness/sdk/settings
import albedo/harness/sdk/storage

fn bundle(strategy: compaction.Strategy) -> extension.Extension {
  extension.Extension(
    "rolling",
    "Incremental summary, recent-user recap, and verbatim conversation tail",
    [],
    [
      extension.TransferPlugin(transfer.adapter()),
      extension.CompactionPlugin(strategy),
      // Drops a table that only cached each request's observation; a build
      // that still uses it creates it again, empty.
      extension.MigrationPlugin(extension.SchemaMigration(
        "rolling_observation",
        migration.Additive,
        observation.apply,
      )),
      extension.CleanPlugin(fn(db, session) {
        storage.forget_session(db, ["rolling_compaction_state"], session)
      }),
    ],
    extension.storage_initialise(rolling.initialise),
    tables: rolling.tables,
    uses: [],
  )
}

pub fn configured_extension(config: rolling.Config) -> extension.Extension {
  bundle(rolling.strategy(fn() { rolling.validate_config(config) }))
}

pub fn extension() -> extension.Extension {
  let bundled = bundle(rolling.with_settings())
  extension.Extension(..bundled, plugins: [
    extension.SettingsPlugin(settings.declaration(rolling.config_section())),
    ..bundled.plugins
  ])
}
