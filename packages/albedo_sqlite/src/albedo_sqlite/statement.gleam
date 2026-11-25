//// Positioned statements from the SQLite driver beneath SQLight.
////
//// A consumer bounds each step and resets a statement before reusing it.
//// The driver releases the native statement when its reference is collected.

import gleam/dynamic.{type Dynamic}
import sqlight

pub type Statement

@external(erlang, "esqlite3", "prepare")
pub fn prepare(
  db: sqlight.Connection,
  sql: String,
) -> Result(Statement, Dynamic)

@external(erlang, "esqlite3", "bind")
pub fn bind(statement: Statement, arguments: List(String)) -> Dynamic

@external(erlang, "esqlite3", "step")
pub fn esqlite_step(statement: Statement) -> Dynamic

@external(erlang, "esqlite3", "reset")
pub fn reset(statement: Statement) -> Dynamic

@external(erlang, "esqlite3", "bind_null")
pub fn bind_null(statement: Statement, index: Int) -> Dynamic

@external(erlang, "esqlite3", "bind_int64")
pub fn bind_int64(statement: Statement, index: Int, value: Int) -> Dynamic

@external(erlang, "esqlite3", "bind_double")
pub fn bind_double(statement: Statement, index: Int, value: Float) -> Dynamic

@external(erlang, "esqlite3", "bind_text")
pub fn bind_text(statement: Statement, index: Int, value: BitArray) -> Dynamic

@external(erlang, "esqlite3", "bind_blob")
pub fn bind_blob(statement: Statement, index: Int, value: BitArray) -> Dynamic

@external(erlang, "esqlite3", "error_info")
pub fn error_info(db: sqlight.Connection) -> Dynamic
