//// Entry points for `test/contract/run.py` (robot-docs/testing.md#cross-language-contracts).
////
//// `main` runs the Gleam-driven properties of every contract, each against
//// one Python peer the run shares, then halts the VM with 0 when all pass.
//// `ALBEDO_CONTRACTS`, a comma-separated list of contract names, selects
//// some. `serve` answers the Python-driven properties' batches.
////
//// To add a contract, give it a module here with its properties and `ops`,
//// and list both below. The module name is not `_test`, so `gleam test`
//// does not start the Python peer.

import albedo/contract/kernel_frames
import albedo/contract/openapi_encodings
import albedo/contract/pairing_addresses
import albedo/contract/peer.{type Peer}
import albedo/contract/similarity
import albedo/contract/skill_mentions
import albedo_env
import albedo_protect
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/io
import gleam/list
import gleam/string

fn properties() -> List(#(String, String, fn(Peer) -> Nil)) {
  [
    #(
      kernel_frames.contract,
      "the kernel reads every daemon packet",
      kernel_frames.the_kernel_reads_every_daemon_packet,
    ),
    #(
      kernel_frames.contract,
      "the kernel refuses broken daemon frames",
      kernel_frames.the_kernel_refuses_broken_daemon_frames,
    ),
    #(
      similarity.contract,
      "code similarity agrees with difflib",
      similarity.at_least_agrees_with_difflib,
    ),
    #(
      kernel_frames.contract,
      "a reply nested past the kernel's reader reaches it as too_deep",
      kernel_frames.a_reply_nested_past_the_kernel_reader_reaches_it_as_too_deep,
    ),
    #(
      openapi_encodings.contract,
      "session events match their OpenAPI schema",
      openapi_encodings.session_events_match_their_schema,
    ),
  ]
}

fn ops() -> List(peer.Op) {
  list.flatten([
    kernel_frames.ops(),
    skill_mentions.ops(),
    pairing_addresses.ops(),
  ])
}

pub fn main() -> Nil {
  let selected = selected_contracts()
  let python = peer.start()
  let failed =
    properties()
    |> list.filter(fn(property) { selected(property.0) })
    |> list.filter(fn(property) {
      let #(contract, name, run) = property
      case albedo_protect.rescue(fn() { run(python) }) {
        Ok(Nil) -> {
          io.println("ok      " <> contract <> ": " <> name)
          False
        }
        Error(crash) -> {
          let report =
            decode.run(
              crash.reason,
              decode.at([atom.create("message")], decode.string),
            )
          io.println(
            "FAILED  "
            <> contract
            <> ": "
            <> name
            <> "\n"
            <> case report {
              Ok(message) -> message
              Error(_) -> albedo_protect.describe(crash.reason)
            },
          )
          True
        }
      }
    })
  peer.stop(python)
  halt(case failed {
    [] -> 0
    _ -> 1
  })
}

fn selected_contracts() -> fn(String) -> Bool {
  case albedo_env.get("ALBEDO_CONTRACTS") {
    "" -> fn(_) { True }
    names -> {
      let names = string.split(names, ",")
      fn(name) { list.contains(names, name) }
    }
  }
}

pub fn serve() -> Nil {
  peer.serve(ops())
  halt(0)
}

@external(erlang, "erlang", "halt")
fn halt(status: Int) -> Nil
