//// Installation and lifecycle hooks for the rolling compaction strategy.

import albedo_ext_rolling/migrations/observation
import albedo_ext_rolling/transfer
import albedo_rolling as rolling
import albedo_sdk/compaction
import albedo_sdk/extension
import albedo_sdk/follow
import albedo_sdk/migration
import albedo_sdk/settings
import albedo_sdk/storage
import gleam/dynamic/decode
import gleam/result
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
        observation.apply,
      )),
      extension.CleanPlugin(clear_summary),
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

fn clear_summary(
  db: sqlight.Connection,
  session: String,
) -> Result(Nil, String) {
  storage.forget_session(db, ["rolling_compaction_state"], session)
}

fn follow_history(
  db: sqlight.Connection,
  change: follow.Change,
) -> Result(Nil, String) {
  case change {
    follow.Truncated(session, _) -> {
      // A replay can match the old user fingerprint with different answers.
      // Discard the summary in the same transaction that cuts the transcript.
      use installed <- result.try(storage.rows(
        db,
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='rolling_compaction_state')",
        [],
        decode.field(0, decode.int, decode.success),
      ))
      case installed {
        [1] -> clear_summary(db, session)
        [0] -> Ok(Nil)
        _ -> Error("could not inspect installed rolling storage")
      }
    }
    follow.Forked(..) | follow.WorktreeRemoved(..) | follow.WorktreeCreated ->
      Ok(Nil)
  }
}
