//// Recorded Python process ownership from live and staged kernel links.
//// Live records override staged records; a failed stage read contributes none.
//// Extensions read it through the `kernel_resources` capability `capability`
//// builds (`sdk/kernel.Resources`).

import albedo/harness/kernel/link
import albedo/harness/sdk/kernel.{type RecordedKernel, RecordedKernel} as sdk_kernel
import albedo/harness/sdk/storage
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/result

/// The `kernel_resources` capability.
pub fn capability() -> sdk_kernel.Resources {
  sdk_kernel.Resources(recorded: recorded_kernels)
}

/// Every session's recorded kernel, keyed by session ID. It lists other
/// sessions, so `capability.functions` gates it under `Sessions` for the
/// handle the extension passes.
fn recorded_kernels(
  handle: storage.Storage,
) -> Result(Dict(String, RecordedKernel), String) {
  use _ <- result.map(storage.permit(
    handle,
    "albedo/harness/kernel/resources",
    "recorded_kernels",
  ))
  let db = storage.ledger(handle)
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

fn parse_owned(owned: String) -> RecordedKernel {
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
  RecordedKernel(pid, pgid, groups)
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
