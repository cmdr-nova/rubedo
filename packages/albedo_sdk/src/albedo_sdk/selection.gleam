//// The `selection` capability: the daemon's saved extension selection as
//// an extension may read and change it. The host builds it from the core
//// selection (`albedo/composition/selection`), which owns
//// `extensions.json` and each session's choices; an extension never reads
//// those itself.

import albedo_sdk/extension/grants
import albedo_sdk/generated/sql/extension_sql
import albedo_sdk/storage
import albedo_sqlite
import gleam/option.{type Option}
import gleam/result
import sqlight

pub type Selection {
  Selection(
    /// Whether the named extension runs for sessions that make no choice of
    /// their own: the built-in defaults with the user's global choices
    /// applied, which is what mounts an extension's service. An unreadable
    /// `extensions.json` keeps the built-in defaults.
    enabled_by_default: fn(String) -> Bool,
    /// Whether a session permits a globally enabled extension. A failed read denies delivery.
    session_allows: fn(storage.Storage, String, String) -> Bool,
    /// The models whose context cap the user raised for every session.
    raised_caps: fn() -> List(String),
    /// Raises (`True`) or restores (`False`) a model's context cap for every
    /// session.
    raise_cap: fn(String, Bool) -> Result(Nil, String),
  )
}

/// The identity of this extension's current explicit session opt-in. A
/// disable or return to inheritance revokes it atomically with the choice.
pub fn grant_in(
  db: storage.Storage,
  conn: sqlight.Connection,
  session: String,
) -> Result(Option(String), String) {
  use _ <- result.try(permit_grant(db, "grant_in", session))
  extension_sql.grant(conn, session, storage.extension(db))
  |> albedo_sqlite.optional_first
}

/// Start using the current explicit opt-in. A global default by itself
/// never grants permission to export a conversation.
pub fn acquire_grant_in(
  db: storage.Storage,
  conn: sqlight.Connection,
  session: String,
) -> Result(Option(String), String) {
  use _ <- result.try(permit_grant(db, "acquire_grant_in", session))
  use _ <- result.try(extension_sql.acquire_grant(
    conn,
    session,
    storage.extension(db),
  ))
  grant_in(db, conn, session)
}

/// Check the daemon default on the writer. If a live edit turned the extension
/// off, retire inherited grants before running the caller's operation. A refused
/// network send or a transaction the caller rolls back cannot revive them.
pub fn with_effective_default(
  db: storage.Storage,
  read_default: fn() -> Bool,
  run: fn(sqlight.Connection, Bool) -> Result(a, String),
) -> Result(a, String) {
  use _ <- result.try(storage.permit(
    db,
    "albedo_sdk/selection",
    "with_effective_default",
  ))
  use conn <- storage.writing(db)
  let enabled = read_default()
  use _ <- result.try(grants.observe(conn, storage.extension(db), enabled))
  run(conn, enabled)
}

/// Read the token for the current selection. The caller supplies the
/// daemon's resolved default on a writer and a session override takes precedence.
pub fn effective_grant_in(
  db: storage.Storage,
  conn: sqlight.Connection,
  session: String,
  enabled_by_default: Bool,
) -> Result(Option(String), String) {
  use _ <- result.try(permit_grant(db, "effective_grant_in", session))
  use _ <- result.try(grants.observe(
    conn,
    storage.extension(db),
    enabled_by_default,
  ))
  current_token(db, conn, session, enabled_by_default)
}

fn current_token(
  db: storage.Storage,
  conn: sqlight.Connection,
  session: String,
  enabled_by_default: Bool,
) -> Result(Option(String), String) {
  extension_sql.effective_grant(
    db: conn,
    name: storage.extension(db),
    session:,
    enabled: enabled_int(enabled_by_default),
  )
  |> albedo_sqlite.optional_first
}

/// Acquire a token for this extension while its effective selection is on.
/// This preserves delivery state when an override and its default agree.
pub fn acquire_effective_grant_in(
  db: storage.Storage,
  conn: sqlight.Connection,
  session: String,
  enabled_by_default: Bool,
) -> Result(Option(String), String) {
  use _ <- result.try(permit_grant(db, "acquire_effective_grant_in", session))
  use _ <- result.try(grants.observe(
    conn,
    storage.extension(db),
    enabled_by_default,
  ))
  use _ <- result.try(extension_sql.acquire_effective_grant(
    db: conn,
    name: storage.extension(db),
    session:,
    enabled: enabled_int(enabled_by_default),
  ))
  current_token(db, conn, session, enabled_by_default)
}

/// Whether `session` permits this extension according to `session_extensions`.
pub fn session_allows_in(
  db: storage.Storage,
  conn: sqlight.Connection,
  session: String,
) -> Result(Bool, String) {
  use _ <- result.try(permit_grant(db, "session_allows_in", session))
  use allowed <- result.map(
    extension_sql.session_allows(
      db: conn,
      session:,
      name: storage.extension(db),
    )
    |> albedo_sqlite.first(missing: "session_allows unavailable"),
  )
  allowed == 1
}

fn permit_grant(
  db: storage.Storage,
  function: String,
  session: String,
) -> Result(Nil, String) {
  use _ <- result.try(storage.permit(db, "albedo_sdk/selection", function))
  storage.permit_session(db, "albedo_sdk/selection", function, session)
}

fn enabled_int(enabled: Bool) -> Int {
  case enabled {
    True -> 1
    False -> 0
  }
}
