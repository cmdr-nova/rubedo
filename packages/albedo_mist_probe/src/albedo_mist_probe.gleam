//// A probe for the workspace package build: it depends on the vendored mist,
//// whose Hex dependencies include rebar3 packages such as hpack_erl, so its
//// Nix derivation proves a package can build on a `vendor/` path dependency.
//// Plan step D1 deletes it, once albedo_sdk depends on mist for real.

import gleam/bytes_tree
import gleam/erlang/process
import gleam/http/response
import gleam/otp/actor
import gleam/otp/static_supervisor
import mist

/// Starts mist on an OS-assigned loopback port, answering every request with
/// an empty 204, and returns its supervisor with the port it listens on.
pub fn start() -> Result(#(static_supervisor.Supervisor, Int), actor.StartError) {
  let ports = process.new_subject()
  let started =
    mist.new(fn(_request) {
      response.new(204) |> response.set_body(mist.Bytes(bytes_tree.new()))
    })
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(port, _scheme, _interface) {
      process.send(ports, port)
    })
    |> mist.start
  case started {
    Ok(actor.Started(data: supervisor, ..)) -> {
      let assert Ok(port) = process.receive(ports, 5000)
      Ok(#(supervisor, port))
    }
    Error(error) -> Error(error)
  }
}
