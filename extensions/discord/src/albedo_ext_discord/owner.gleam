import albedo_sdk/supervisor_owner
import gleam/erlang/process.{type Pid}

pub fn start(
  store_owner: Pid,
  start: fn() -> Result(Pid, String),
  register: fn(fn() -> Nil) -> Result(Nil, String),
) -> Result(Nil, String) {
  supervisor_owner.start(store_owner, start, register)
}
