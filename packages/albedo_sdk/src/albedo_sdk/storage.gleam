//// One extension's handle on the daemon's store, scoped to that extension's
//// name and the tables it declares in `extension.Extension.tables`.
////
//// The host builds a handle for each extension and passes it in the
//// contexts and callbacks that extension receives. Extensions run their own
//// SQL through this module instead of `sdk/store`. Only the tables the
//// extension declares may appear in that SQL. The `albedo_table_ownership`
//// and `albedo_extension_raw_store` lint rules check this. Nothing checks it
//// at run time: the handle carries the scope so the declaration has one
//// owner, and the connection a callback receives is the shared writer's or a
//// reader's.
////
//// A shared extension library (robot-docs/extensions.md) runs its SQL under
//// the handle of the extension that owns its tables, even when another
//// extension calls it. It declares that `Owner`, and an extension that calls
//// it declares the owner with `extension.FeaturePlugin`. The host grants
//// that extension's handle the owner, and the library's functions run their
//// SQL under `as_owner(caller, owner, session)`, never
//// under the caller's handle, and `as_owner` applies the session rule of
//// `permit_session` to the session the call names.
////
//// Typed core and SDK operations, such as `sdk/history`, `sdk/family`, or an
//// `input.Inbox` callback, take the handle too. Core owns the tables they
//// touch and runs their statements: the SDK functions reach core's
//// operations through `core`, which only the host and the SDK call. The
//// handle also carries the capabilities its extension declares in
//// `uses`, so the SDK functions `capability.functions` lists refuse a handle
//// whose extension does not declare their capability (`permit`). A handle
//// the host gives for one session's work is bound to that session (`bind`),
//// and the SDK functions `capability.session_functions` lists read the
//// bound session freely but another session's data only with the
//// capability (`permit_session`).

import albedo_sdk/capability.{type Capability}
import albedo_sdk/core_tables
import albedo_sdk/store
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/list
import gleam/option.{type Option, None, Some}
import sqlight

pub opaque type Storage {
  Storage(
    store: store.Store,
    extension: String,
    tables: List(String),
    granted: List(Owner),
    uses: Uses,
    /// The session the host gave this handle for, if any: a context that
    /// carries a session binds its handle to it.
    session: Option(String),
  )
}

/// Which capabilities a handle's holder may use.
type Uses {
  /// A handle the host built for itself: every capability.
  Host
  /// A handle for the extension `by`, which declares `uses`.
  Declared(by: String, uses: List(Capability))
}

/// The extension that owns a shared library's tables, and those tables.
pub opaque type Owner {
  Owner(extension: String, tables: List(String))
}

/// The owner a shared library declares for its tables: the owning
/// extension's name and the `tables` constant that extension declares. Only
/// a shared library calls this, which the `albedo_extension_raw_store` lint
/// rule checks.
pub fn owned_by(extension: String, tables: List(String)) -> Owner {
  Owner(extension:, tables:)
}

/// The handle the host gives the extension named `extension`, which declares
/// `tables`. Only the host calls this: an extension receives its handle in a
/// context, and the `albedo_extension_raw_store` lint rule refuses this call
/// from extension code.
pub fn new(
  store: store.Store,
  extension: String,
  tables: List(String),
) -> Storage {
  Storage(store:, extension:, tables:, granted: [], uses: Host, session: None)
}

/// The handle core code passes to the typed SDK and core operations that
/// take one: no extension, no tables, and every capability. Only the host
/// calls this, which the `albedo_extension_raw_store` lint rule checks.
pub fn host(store: store.Store) -> Storage {
  new(store, "", [])
}

/// `storage` with the owners of the shared libraries its extension declares
/// with `extension.FeaturePlugin`. Only the host calls this.
pub fn grant(storage: Storage, owners: List(Owner)) -> Storage {
  Storage(..storage, granted: owners)
}

/// `storage` limited to the capabilities `uses`, which its extension
/// declares. Only the host calls this.
pub fn declare(storage: Storage, uses: List(Capability)) -> Storage {
  Storage(..storage, uses: Declared(storage.extension, uses))
}

/// `storage` bound to `session`, the session the context that carries it
/// works for, so the `capability.session_functions` read that session's
/// data without a capability. Only the host calls this, where it scopes a
/// context that carries a session.
pub fn bind(storage: Storage, session: String) -> Storage {
  Storage(..storage, session: Some(session))
}

/// Ok when this handle may call `function` of `module`, an SDK function
/// that `capability.functions` lists: always for a host handle, and for an
/// extension's handle when its extension declares every capability the
/// list names for it. Otherwise the refusal `capability.refusal` logs for
/// the first one missing. A function the list does not name is refused, so
/// a misspelt check fails closed.
pub fn permit(
  storage: Storage,
  module: String,
  function: String,
) -> Result(Nil, String) {
  case capability.of_function(module, function), storage.uses {
    [], _ ->
      Error(module <> "." <> function <> " is not in capability.functions")
    _, Host -> Ok(Nil)
    wanted, Declared(by:, uses:) ->
      case list.find(wanted, fn(each) { !list.contains(uses, each) }) {
        Error(Nil) -> Ok(Nil)
        Ok(missing) -> Error(capability.refusal(by, missing))
      }
  }
}

/// Ok when this handle may call `function` of `module`, an SDK function
/// that `capability.session_functions` lists, to read the data of
/// `session`: always for a host handle, when the handle is bound to
/// `session`, and when its extension declares the capability the list
/// names. Otherwise the refusal `capability.refusal` logs. A function the
/// list does not name is refused, so a misspelt check fails closed.
pub fn permit_session(
  storage: Storage,
  module: String,
  function: String,
  session: String,
) -> Result(Nil, String) {
  case capability.of_session_function(module, function) {
    Error(Nil) ->
      Error(
        module <> "." <> function <> " is not in capability.session_functions",
      )
    Ok(wanted) -> reads_session(storage, session, wanted)
  }
}

/// The session rule `permit_session` and `as_owner` share: a host handle
/// and a handle bound to `session` read it, and any other handle only when
/// its extension declares `wanted`.
fn reads_session(
  storage: Storage,
  session: String,
  wanted: Capability,
) -> Result(Nil, String) {
  case storage.uses {
    Host -> Ok(Nil)
    Declared(..) if storage.session == Some(session) -> Ok(Nil)
    Declared(by:, uses:) ->
      case list.contains(uses, wanted) {
        True -> Ok(Nil)
        False -> Error(capability.refusal(by, wanted))
      }
  }
}

/// The handle a shared library runs its SQL under when `caller` calls it
/// for the data of `session`: the caller's own when its extension is the
/// owner, and otherwise the owner's, scoped to the owner's tables and
/// keeping the caller's capabilities and bound session. An error when the
/// caller's extension does not declare the owner, or when `session` is
/// another session than the caller's handle is bound to and its extension
/// does not declare `History`, as for the `capability.session_functions`.
/// Pass `None` only for work that touches no session's data, such as
/// creating the owner's tables.
pub fn as_owner(
  caller: Storage,
  owner: Owner,
  session: Option(String),
) -> Result(Storage, String) {
  use <- result_try(case session {
    Some(session) -> reads_session(caller, session, capability.History)
    None -> Ok(Nil)
  })
  case caller.extension == owner.extension {
    True -> Ok(caller)
    False ->
      case
        list.any(caller.granted, fn(held) { held.extension == owner.extension })
      {
        True ->
          Ok(Storage(
            caller.store,
            owner.extension,
            owner.tables,
            [],
            caller.uses,
            caller.session,
          ))
        False ->
          Error(
            caller.extension
            <> " calls a feature of "
            <> owner.extension
            <> " without declaring it in an extension.FeaturePlugin",
          )
      }
  }
}

fn result_try(
  checked: Result(Nil, String),
  next: fn() -> Result(a, String),
) -> Result(a, String) {
  case checked {
    Ok(Nil) -> next()
    Error(reason) -> Error(reason)
  }
}

/// The name of the extension this handle belongs to.
pub fn extension(storage: Storage) -> String {
  storage.extension
}

/// The tables this handle's extension declares.
pub fn tables(storage: Storage) -> List(String) {
  storage.tables
}

/// The shared store, for the SDK and core modules that implement typed
/// operations over it. Only the host calls this: extension code passes the
/// handle itself, and the `albedo_extension_raw_store` lint rule refuses
/// this call there.
pub fn ledger(storage: Storage) -> store.Store {
  storage.store
}

/// The operations over core's tables the host started the store with, for
/// the SDK modules that expose them (`sdk/core_tables`). Only the host and
/// the SDK call this: extension code calls those modules, which check the
/// handle's capabilities first, and the `albedo_extension_raw_store` lint
/// rule refuses this call there.
pub fn core(storage: Storage) -> core_tables.Tables {
  store.tables(storage.store)
}

/// `store.query`: `run` on the writer, waiting while the store lives.
pub fn query(storage: Storage, run: fn(sqlight.Connection) -> a) -> a {
  store.query(storage.store, run)
}

/// `store.query_then`: queue `run` on the writer and deliver its result
/// after it commits.
pub fn query_then(
  storage: Storage,
  run: fn(sqlight.Connection) -> a,
  delivered: fn(a) -> Nil,
) -> Nil {
  store.query_then(storage.store, run, delivered)
}

/// `store.snapshot`: `run` in one read snapshot.
pub fn snapshot(storage: Storage, run: fn(sqlight.Connection) -> a) -> a {
  store.snapshot(storage.store, run)
}

/// `store.capture_snapshot`: `run` on the separate capture lane.
pub fn capture_snapshot(
  storage: Storage,
  run: fn(Option(sqlight.Connection)) -> a,
) -> a {
  store.capture_snapshot(storage.store, run)
}

/// `store.write`: one statement for its effect.
pub fn write(
  storage: Storage,
  sql: String,
  arguments: List(sqlight.Value),
) -> Result(Nil, String) {
  store.write(storage.store, sql, arguments)
}

/// `store.writing`: `run` on the writer, an error once the store closed.
pub fn writing(
  storage: Storage,
  run: fn(sqlight.Connection) -> Result(a, String),
) -> Result(a, String) {
  store.writing(storage.store, run)
}

/// `store.reading`: `run` on a reader, an error once the store closed.
pub fn reading(
  storage: Storage,
  run: fn(sqlight.Connection) -> Result(a, String),
) -> Result(a, String) {
  store.reading(storage.store, run)
}

/// `store.read`: rows from a reader.
pub fn read(
  storage: Storage,
  sql: String,
  arguments: List(sqlight.Value),
  decoder: decode.Decoder(a),
) -> Result(List(a), String) {
  store.read(storage.store, sql, arguments, decoder)
}

/// `store.initialise`: batch schema work before normal writers start.
pub fn initialise(
  storage: Storage,
  body: fn() -> Result(a, String),
) -> Result(a, String) {
  store.initialise(storage.store, body)
}

/// `store.owner`: the writer's process.
pub fn owner(storage: Storage) -> process.Pid {
  store.owner(storage.store)
}

/// `store.stop_before_close`: run `stop` before the store closes.
pub fn stop_before_close(
  storage: Storage,
  stop: fn() -> Nil,
) -> Result(Nil, String) {
  store.stop_before_close(storage.store, stop)
}

/// `store.exec`: statements that return nothing, such as a schema.
pub fn exec(db: sqlight.Connection, sql: String) -> Result(Nil, String) {
  store.exec(db, sql)
}

/// `store.run`: one statement for its effect.
pub fn run(
  db: sqlight.Connection,
  sql: String,
  arguments: List(sqlight.Value),
) -> Result(Nil, String) {
  store.run(db, sql, arguments)
}

/// `store.rows`: every row the statement returns.
pub fn rows(
  db: sqlight.Connection,
  sql: String,
  arguments: List(sqlight.Value),
  decoder: decode.Decoder(a),
) -> Result(List(a), String) {
  store.rows(db, sql, arguments, decoder)
}

/// `store.one`: the first row, or `missing` when there is none.
pub fn one(
  db: sqlight.Connection,
  sql: String,
  arguments: List(sqlight.Value),
  decoder: decode.Decoder(a),
  missing: String,
) -> Result(a, String) {
  store.one(db, sql, arguments, decoder, missing)
}

/// `store.transaction`: commit `body` on success, roll it back on failure.
pub fn transaction(
  db: sqlight.Connection,
  body: fn() -> Result(a, String),
) -> Result(a, String) {
  store.transaction(db, body)
}

/// `store.transaction_with`: `transaction` for a body that fails with the
/// caller's own error type. Any error of `body` rolls it back and is
/// answered as it is; `failed` turns a failure to begin or commit into that
/// type, as a body turns the `String` errors of `rows`, `one`, and `run`.
pub fn transaction_with(
  db: sqlight.Connection,
  failed: fn(String) -> e,
  body: fn() -> Result(a, e),
) -> Result(a, e) {
  store.transaction_with(db, failed, body)
}

/// `store.after_commit`: run `callback` once the write `db` belongs to
/// commits.
pub fn after_commit(db: sqlight.Connection, callback: fn() -> Nil) -> Nil {
  store.after_commit(db, callback)
}

/// `store.forget_session`: delete the rows `tables` keep for `session`. Name
/// the tables as string literals, so the lint can check that they are
/// declared.
pub fn forget_session(
  db: sqlight.Connection,
  tables: List(String),
  session: String,
) -> Result(Nil, String) {
  store.forget_session(db, tables, session)
}

/// `store.add_columns`: add each `#(name, type)` column `table` lacks. Name
/// the table as a string literal, so the lint can check that it is declared.
pub fn add_columns(
  db: sqlight.Connection,
  table: String,
  columns: List(#(String, String)),
) -> Result(Nil, String) {
  store.add_columns(db, table, columns)
}
