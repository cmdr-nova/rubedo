//// Where each session's processes can be found: its name and workspace, and
//// the kernel and job process groups the daemon last recorded for it. The
//// kernel samples the process table and does the attribution
//// (`albedo_resources.py`); the daemon only knows who owns what.

import albedo/harness/sdk/kernel.{type RecordedKernel}
import albedo/harness/sdk/sessions
import albedo/harness/sdk/storage
import gleam/dict.{type Dict}
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

pub type Owner {
  Owner(id: String, name: String, cwd: String, kernel: Option(RecordedKernel))
}

/// The session `id` (or named `id`), with its kernel when one is recorded.
pub fn one(
  db: storage.Storage,
  resources: kernel.Resources,
  id: String,
) -> Result(Owner, String) {
  use kernels <- result.try(resources.recorded(db))
  use found <- result.try(sessions.find(db, id))
  case found {
    Some(summary) -> Ok(owner(kernels, summary))
    None -> Error("no session " <> id)
  }
}

/// Every session that has a kernel recorded.
pub fn all(
  db: storage.Storage,
  resources: kernel.Resources,
) -> Result(List(Owner), String) {
  use kernels <- result.try(resources.recorded(db))
  use found <- result.map(sessions.all(db))
  list.map(found, owner(kernels, _))
  |> list.filter(fn(owner) { option.is_some(owner.kernel) })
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

fn owner(
  kernels: Dict(String, RecordedKernel),
  summary: sessions.Summary,
) -> Owner {
  Owner(
    summary.names.id,
    sessions.label(summary.names),
    summary.cwd,
    dict.get(kernels, summary.names.id) |> option.from_result,
  )
}
