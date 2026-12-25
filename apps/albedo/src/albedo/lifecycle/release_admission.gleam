//// Optional host-controlled HTTP admission for release rehearsals.
//// This counts only handler execution, not background jobs or streams.

import albedo_env

pub type Gate

@external(erlang, "albedo_release_admission", "start")
pub fn start(path: String) -> Gate

@external(erlang, "albedo_release_admission", "admit")
pub fn admit(gate: Gate, run: fn() -> a, reject: fn() -> a) -> a

@external(erlang, "albedo_release_admission", "status")
pub fn status(gate: Gate) -> #(Bool, Bool, Int, Bool)

pub fn background_configured() -> Bool {
  albedo_env.get("ALBEDO_RELEASE_BACKGROUND_FILE") != ""
}

pub fn background_open() -> Bool {
  background_permitted(albedo_env.get("ALBEDO_RELEASE_BACKGROUND_FILE"))
}

@external(erlang, "albedo_release_admission", "background_permitted")
pub fn background_permitted(path: String) -> Bool
