//// Installation and lifecycle hooks for the rolling compaction strategy.

import albedo_ext_rolling/generated/sql/migrations/observation_sql
import albedo_ext_rolling/transfer
import albedo_rolling as rolling
import albedo_sdk/compaction
import albedo_sdk/extension
import albedo_sdk/follow
import albedo_sdk/migration
import albedo_sdk/settings
import sqlight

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
        observation_sql.drop_observation_table,
      )),
      extension.CleanPlugin(rolling.forget_session),
      extension.FollowPlugin(follow_history),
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

fn follow_history(
  db: sqlight.Connection,
  change: follow.Change,
) -> Result(Nil, String) {
  case change {
    follow.Truncated(session, _) -> rolling.truncate(db, session)
    follow.Forked(..) | follow.WorktreeRemoved(..) | follow.WorktreeCreated ->
      Ok(Nil)
  }
}
