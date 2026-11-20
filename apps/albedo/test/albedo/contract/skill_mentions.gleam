//// Skill mentions: the daemon's side of the contract.
////
//// `test/contract/skill_mentions_test.py` asks which skill names the daemon
//// activates from each generated draft, and checks that the TUI and web
//// composers offer completion exactly where it would
//// (robot-docs/testing.md#cross-language-contracts).

import albedo/contract/peer
import albedo_sdk/skills/mentions
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/list

pub const contract = "skill_mentions"

pub fn ops() -> List(peer.Op) {
  [peer.Op(contract:, op: "names", run: names)]
}

fn names(cases: List(Dynamic)) -> List(Json) {
  use case_ <- list.map(cases)
  case decode.run(case_, decode.at(["text"], decode.string)) {
    Ok(text) -> json.array(mentions.names(text), json.string)
    Error(_) -> json.null()
  }
}
