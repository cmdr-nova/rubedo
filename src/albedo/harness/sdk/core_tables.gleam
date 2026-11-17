//// The typed operations over core's tables that the host injects into the
//// store. Core keeps the schema and migrations of the session, family,
//// transcript, mail, image, request, and transfer tables, and runs every
//// statement on them. The SDK modules that expose those reads and writes
//// (`sdk/sessions`, `sdk/family`, `sdk/history`, `sdk/search`, `sdk/mail`,
//// `sdk/images`, `sdk/request_history`, `sdk/transfer`) keep their checks
//// and logic, and reach the rows through these records.
////
//// The host builds one `Tables` and starts the store with it
//// (`store.start`), so every `storage.Storage` handle carries it. SDK code
//// reads it with `storage.core`, which extension code may not call (the
//// `albedo_extension_raw_store` lint rule): an extension uses the SDK
//// functions, which run the capability checks first.
////
//// Every operation takes the connection to run on, so the SDK function
//// that calls several of them in one snapshot or transaction keeps them in
//// it, and an error is the store's message as a `String`. The values they
//// answer are typed in modules below the store, such as `sdk/session_info`
//// and `sdk/session_identity`, so the SDK modules that hand them on can
//// name them.

import albedo/harness/sdk/session_identity.{type Address, type Member, type Stub}
import albedo/harness/sdk/session_info.{type Names, type Standing, type Summary}
import gleam/option.{type Option}
import gleam/set.{type Set}
import sqlight.{type Connection}

/// Every record of operations core injects.
pub type Tables {
  Tables(sessions: Sessions, family: Family)
}

/// Reads of core's `sessions` table, with each child's family name.
pub type Sessions {
  Sessions(
    /// The names of each listed session that has a row, in no particular
    /// order.
    names: fn(Connection, List(String)) -> Result(List(Names), String),
    /// The names and workspace of each listed session that has a row, in
    /// no particular order.
    summaries: fn(Connection, List(String)) -> Result(List(Summary), String),
    /// The session with the ID `key`, else the most recently active one
    /// whose family name, given name, or title is `key`.
    find: fn(Connection, String) -> Result(Option(Summary), String),
    /// Every session, importing ones included, in storage order.
    all: fn(Connection) -> Result(List(Summary), String),
    /// Whether any session works in the workspace, as its `cwd` or the
    /// workspace it asked to move to.
    occupied: fn(Connection, String) -> Result(Bool, String),
    /// The session's standing, or `None` when it has no row.
    standing: fn(Connection, String) -> Result(Option(Standing), String),
    /// Those of the listed sessions a transfer is still importing.
    importing: fn(Connection, List(String)) -> Result(Set(String), String),
  )
}

/// Reads and writes of core's family tables, `session_family` and
/// `family_remote`, and the family facts the `sessions` table keeps.
pub type Family {
  Family(
    /// The session's family membership, or `None` for a root.
    member: fn(Connection, String) -> Result(Option(Member), String),
    /// The parent's children in creation order, closed ones included.
    children: fn(Connection, String) -> Result(List(Member), String),
    /// The children of the parent (the second argument) named the third.
    named: fn(Connection, String, String) -> Result(List(Member), String),
    /// The session's ID with its family name, else the name it was given,
    /// else its title; `None` when it has no row.
    address: fn(Connection, String) -> Result(Option(Address), String),
    /// The remote relative of the caller (the second argument) a move left
    /// behind, named by the third: "parent", its name, or its ID.
    remote: fn(Connection, String, String) -> Result(Option(Stub), String),
    /// The session that started the session as a peer, if it recorded one.
    started_by: fn(Connection, String) -> Result(Option(String), String),
    /// The session's role metadata, or `None` when it has no row.
    role: fn(Connection, String) -> Result(Option(String), String),
    /// Saves the role (the third argument) of an existing session.
    set_role: fn(Connection, String, String) -> Result(Nil, String),
    /// The child's effective workspace and verifier command, when it
    /// records a nonempty one.
    verifier: fn(Connection, String) ->
      Result(Option(#(String, String)), String),
    /// Saves a child's verifier command (the third argument).
    set_verifier: fn(Connection, String, String) -> Result(Nil, String),
    /// Whether a session outside every family was closed as a peer; the
    /// error `session not found` when it has no row.
    peer_closed: fn(Connection, String) -> Result(Bool, String),
  )
}
