//// The checklist extension's top module. It exports the constructors the
//// extension registry (`albedo/composition/extensions`) installs, and the
//// registry imports only this module.

import albedo_ext_checklist/extension as checklist
import albedo_ext_checklist/ledger
import albedo_sdk/extension
import albedo_sdk/storage
import gleam/int
import gleam/json
import gleam/list
import gleam/result

pub fn extension() -> extension.Extension {
  checklist.extension()
}

/// The retained checklist in creation order, suitable for a replacement plan.
pub fn plan(
  store: storage.Storage,
  session: String,
) -> Result(List(json.Json), String) {
  ledger.items(store, session)
  |> result.map(fn(items) {
    items
    |> list.sort(fn(a, b) { int.compare(a.id, b.id) })
    |> list.map(ledger.to_json)
  })
  |> result.map_error(fn(_) { "could not read the session checklist" })
}
