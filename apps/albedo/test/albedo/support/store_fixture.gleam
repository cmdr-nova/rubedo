//// Opens and inspects test stores with independent fixture SQL.

import albedo_sdk/core_tables
import albedo_sdk/extension/grants
import albedo_sdk/generated/sql/extension_sql
import albedo_sdk/store.{type Store}
import albedo_sqlite
import gleam/dynamic/decode
import gleam/otp/actor
import gleam/result
import sqlight

pub fn start(
  path: String,
  tables: core_tables.Tables,
) -> Result(Store, actor.StartError) {
  store.start(path, fn(_) { Ok(Nil) }, tables)
}

pub fn start_with_schema(
  path: String,
  sql: String,
  tables: core_tables.Tables,
) -> Result(Store, actor.StartError) {
  store.start(path, albedo_sqlite.exec(sql, on: _), tables)
}

pub fn read(
  ledger: Store,
  sql: String,
  arguments: List(sqlight.Value),
  decoder: decode.Decoder(a),
) -> Result(List(a), String) {
  store.reading(ledger, albedo_sqlite.rows(
    sql,
    on: _,
    with: arguments,
    expecting: decoder,
  ))
}

pub fn write(
  ledger: Store,
  sql: String,
  arguments: List(sqlight.Value),
) -> Result(Nil, String) {
  store.writing(ledger, albedo_sqlite.run(sql, on: _, with: arguments))
}

pub fn one(
  db: sqlight.Connection,
  sql: String,
  arguments: List(sqlight.Value),
  decoder: decode.Decoder(a),
  missing: String,
) -> Result(a, String) {
  albedo_sqlite.rows(sql, on: db, with: arguments, expecting: decoder)
  |> albedo_sqlite.first(missing:)
}

/// Creates the extension selection tables and publishes `enabled` as the
/// daemon's global defaults, as `grants.publish` does at startup.
pub fn publish_defaults(
  ledger: Store,
  enabled: List(String),
) -> Result(Nil, String) {
  store.writing(ledger, fn(conn) {
    use _ <- result.try(extension_sql.create_session_extensions(conn))
    grants.publish_in(conn, enabled)
  })
}
