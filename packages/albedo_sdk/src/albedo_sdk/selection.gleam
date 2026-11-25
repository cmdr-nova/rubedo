//// The `selection` capability: the daemon's saved extension selection as
//// an extension may read and change it. The host builds it from the core
//// selection (`albedo/composition/selection`), which owns
//// `extensions.json` and each session's choices; an extension never reads
//// those itself.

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
  use _ <- result.try(storage.permit(db, "albedo_sdk/selection", "grant_in"))
  use _ <- result.try(storage.permit_session(
    db,
    "albedo_sdk/selection",
    "grant_in",
    session,
  ))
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
  use _ <- result.try(storage.permit(
    db,
    "albedo_sdk/selection",
    "acquire_grant_in",
  ))
  use _ <- result.try(storage.permit_session(
    db,
    "albedo_sdk/selection",
    "acquire_grant_in",
    session,
  ))
  use _ <- result.try(extension_sql.acquire_grant(
    conn,
    session,
    storage.extension(db),
  ))
  grant_in(db, conn, session)
}
