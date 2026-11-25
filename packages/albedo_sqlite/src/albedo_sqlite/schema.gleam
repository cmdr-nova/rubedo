//// Shared checks for conditional schema changes.

import albedo_sqlite
import albedo_sqlite/generated/sql/schema_sql
import gleam/list
import gleam/result
import gleam/set.{type Set}
import gleam/string
import sqlight

/// Applies the missing owner-local ALTER statements in declaration order.
/// The generator supplies the column names and SQL. The caller owns rollback.
pub fn add_columns(
  on db: sqlight.Connection,
  table table: String,
  additions additions: List(#(String, String)),
) -> Result(List(String), String) {
  use present <- result.try(existing_columns(db, table))
  additions
  |> list.filter(fn(addition) { !set.contains(present, ascii_fold(addition.0)) })
  |> list.try_fold([], fn(added, addition) {
    let #(column, sql) = addition
    use _ <- result.map(albedo_sqlite.exec(sql, on: db))
    [column, ..added]
  })
  |> result.map(list.reverse)
}

pub fn column_names(
  db db: sqlight.Connection,
  table_name table_name: String,
) -> Result(List(String), String) {
  use rows <- result.map(schema_sql.table_columns(db:, name: table_name))
  list.map(rows, fn(row) { row.name })
}

pub fn main_database_path(db: sqlight.Connection) -> Result(String, String) {
  use rows <- result.try(schema_sql.database_list(db:))
  list.find(rows, fn(row) { row.name == "main" })
  |> result.map(fn(row) { row.file })
  |> result.replace_error("main database is unavailable")
}

fn existing_columns(
  db: sqlight.Connection,
  table: String,
) -> Result(Set(String), String) {
  use rows <- result.map(schema_sql.table_columns_including_hidden(
    db:,
    name: table,
  ))
  set.from_list(list.map(rows, fn(row) { ascii_fold(row.name) }))
}

/// Folds identifiers as SQLite does, changing only ASCII letters.
pub fn ascii_fold(name: String) -> String {
  name
  |> string.to_utf_codepoints
  |> list.map(fn(point) {
    let code = string.utf_codepoint_to_int(point)
    case code >= 65 && code <= 90 {
      True -> {
        let assert Ok(lowercase) = string.utf_codepoint(code + 32)
        lowercase
      }
      False -> point
    }
  })
  |> string.from_utf_codepoints
}
