//// Optional host-controlled HTTP admission for release rehearsals.
//// This counts only handler execution, not background jobs or streams.

pub type Gate

@external(erlang, "albedo_release_admission", "start")
pub fn start(path: String) -> Gate

@external(erlang, "albedo_release_admission", "admit")
pub fn admit(gate: Gate, run: fn() -> a, reject: fn() -> a) -> a

@external(erlang, "albedo_release_admission", "status")
pub fn status(gate: Gate) -> #(Bool, Bool, Int, Bool)
