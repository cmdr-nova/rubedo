//// Where each session's processes can be found: its name and workspace, and
//// the kernel and job process groups the daemon last recorded for it. The
//// kernel samples the process table and does the attribution
//// (`albedo_resources.py`); the daemon only knows who owns what.

import albedo/daemon/store
import albedo/harness/extensions/python/link
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import sqlight

/// A session's recorded kernel: its pid and group, and the job groups it
/// reported, as the JSON the kernel link stores them.
pub type Kernel {
  Kernel(pid: Option(Int), pgid: Option(Int), groups: String)
}

pub type Owner {
  Owner(id: String, name: String, cwd: String, kernel: Option(Kernel))
}

const select =
  "SELECT s.id, COALESCE(f.name,NULLIF(s.name,''),s.title), s.cwd
  FROM sessions s
  LEFT JOIN session_family f ON f.session=s.id"

/// The session `id` (or named `id`), with its kernel when one is recorded.
pub fn one(db: store.Store, id: String) -> Result(Owner, String) {
  let kernels = recorded_kernels(db)
  use found <- result.try(store.read(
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
pub fn all(db: store.Store) -> Result(List(Owner), String) {
  let kernels = recorded_kernels(db)
  use rows <- result.map(store.read(db, select, [], row_decoder(kernels)))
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

fn recorded_kernels(db: store.Store) -> Dict(String, Kernel) {
  let staged =
    link.stages(db)
    |> result.unwrap([])
    |> list.fold(dict.new(), fn(acc, record) {
      dict.insert(acc, record.session, parse_owned(record.owned))
    })
  link.all(db)
  |> list.fold(staged, fn(acc, record) {
    dict.insert(acc, record.session, parse_owned(record.owned))
  })
}

fn parse_owned(owned: String) -> Kernel {
  let pid =
    json.parse(owned, decode.at(["pid"], decode.optional(decode.int)))
    |> result.unwrap(None)
  let pgid =
    json.parse(owned, decode.at(["pgid"], decode.optional(decode.int)))
    |> result.unwrap(None)
  let groups =
    json.parse(
      owned,
      decode.at(["groups"], decode.dict(decode.string, decode.dynamic)),
    )
    |> result.map(fn(entries) {
      json.object(
        dict.to_list(entries)
        |> list.map(fn(entry) { #(entry.0, encode_group(entry.1)) }),
      )
      |> json.to_string
    })
    |> result.unwrap("{}")
  Kernel(pid, pgid, groups)
}

fn encode_group(raw: decode.Dynamic) -> json.Json {
  let pgid =
    decode.run(raw, decode.at(["pgid"], decode.optional(decode.int)))
    |> result.unwrap(None)
  let leader =
    decode.run(raw, decode.at(["leader"], decode.optional(decode.string)))
    |> result.unwrap(None)
  json.object([
    #("pgid", json.nullable(pgid, json.int)),
    #("leader", json.nullable(leader, json.string)),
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
