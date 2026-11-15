//// Where each session's processes can be found: its name and workspace, and
//// the kernel and job process groups the daemon last recorded for it. The
//// kernel samples the process table and does the attribution
//// (`albedo_resources.py`); the daemon only knows who owns what.

import albedo/harness/kernel/resources.{type Kernel}
import albedo/harness/sdk/storage
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import sqlight

pub type Owner {
  Owner(id: String, name: String, cwd: String, kernel: Option(Kernel))
}

const select =
  "SELECT s.id, COALESCE(f.name,NULLIF(s.name,''),s.title), s.cwd
  FROM sessions s
  LEFT JOIN session_family f ON f.session=s.id"

/// The session `id` (or named `id`), with its kernel when one is recorded.
pub fn one(db: storage.Storage, id: String) -> Result(Owner, String) {
  let kernels = resources.recorded_kernels(storage.ledger(db))
  use found <- result.try(storage.read(
    db,
    select
      <> " WHERE s.id=? OR f.name=? OR s.name=? OR s.title=? ORDER BY s.id=? DESC, s.activity_seq DESC, s.rowid DESC",
    [
      sqlight.text(id),
      sqlight.text(id),
      sqlight.text(id),
      sqlight.text(id),
      sqlight.text(id),
    ],
    row_decoder(kernels),
  ))
  list.first(found) |> result.replace_error("no session " <> id)
}

/// Every session that has a kernel recorded.
pub fn all(db: storage.Storage) -> Result(List(Owner), String) {
  let kernels = resources.recorded_kernels(storage.ledger(db))
  use rows <- result.map(storage.read(db, select, [], row_decoder(kernels)))
  list.filter(rows, fn(owner) { option.is_some(owner.kernel) })
}

pub fn to_json(owner: Owner) -> json.Json {
  json.object([
    #("id", json.string(owner.id)),
    #("name", json.string(owner.name)),
    #("cwd", json.string(owner.cwd)),
    #(
      "kernel",
      json.nullable(owner.kernel, fn(kernel) {
        json.object([
          #("pid", json.nullable(kernel.pid, json.int)),
          #("pgid", json.nullable(kernel.pgid, json.int)),
          #("groups", json.string(kernel.groups)),
        ])
      }),
    ),
  ])
}

fn row_decoder(kernels: Dict(String, Kernel)) -> decode.Decoder(Owner) {
  use id <- decode.field(0, decode.string)
  use name <- decode.field(1, decode.string)
  use cwd <- decode.field(2, decode.string)
  let kernel = case dict.get(kernels, id) {
    Ok(found) -> Some(found)
    Error(_) -> None
  }
  decode.success(Owner(id, name, cwd, kernel))
}
