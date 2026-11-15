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
//// A public feature module (robot-docs/extensions.md) owns its tables even
//// when another extension calls it. It declares its `Owner`, and an extension
//// that calls it declares that owner with `extension.FeaturePlugin`. The
//// host grants that extension's handle the owner, and the feature's
//// functions run their SQL under `as_owner(caller, owner)`, never under the
//// caller's handle.
////
//// Pass `ledger(storage)` to typed core and SDK operations that take the
//// shared `store.Store`, such as `sdk/history`, `sdk/family`, or an
//// `input.Inbox` callback. Those operations own the core tables they touch.

import albedo/harness/sdk/store
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/list
import gleam/option.{type Option}
import sqlight

pub opaque type Storage {
  Storage(
    store: store.Store,
    extension: String,
    tables: List(String),
    granted: List(Owner),
  )
}

/// The extension that owns a public feature's tables, and those tables.
pub opaque type Owner {
  Owner(extension: String, tables: List(String))
}

/// The owner a public feature module declares: its extension's name and
/// the `tables` constant that extension declares. Only a public feature
/// module calls this, which the `albedo_extension_raw_store` lint rule
/// checks.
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
  Storage(store:, extension:, tables:, granted: [])
}

/// The handle core code passes to the typed SDK and core operations that
/// take one: no extension and no tables. Only the host calls this, which
/// the `albedo_extension_raw_store` lint rule checks.
pub fn host(store: store.Store) -> Storage {
  new(store, "", [])
}

/// `storage` with the owners of the public features its extension declares
/// with `extension.FeaturePlugin`. Only the host calls this.
pub fn grant(storage: Storage, owners: List(Owner)) -> Storage {
  Storage(..storage, granted: owners)
}

/// The handle a public feature runs its SQL under when `caller` calls it:
/// the caller's own when its extension is the owner, and otherwise the
/// owner's, scoped to the owner's tables. An error when the caller's
/// extension does not declare the owner.
pub fn as_owner(caller: Storage, owner: Owner) -> Result(Storage, String) {
  case caller.extension == owner.extension {
    True -> Ok(caller)
    False ->
      case
        list.any(caller.granted, fn(held) { held.extension == owner.extension })
      {
        True -> Ok(Storage(caller.store, owner.extension, owner.tables, []))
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

/// The name of the extension this handle belongs to.
pub fn extension(storage: Storage) -> String {
  storage.extension
}

/// The tables this handle's extension declares.
pub fn tables(storage: Storage) -> List(String) {
  storage.tables
}

/// The shared store, for typed core and SDK operations that take one. Do not
/// run the extension's own SQL through it: use this module's operations.
pub fn ledger(storage: Storage) -> store.Store {
  storage.store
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
