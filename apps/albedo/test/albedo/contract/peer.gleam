//// The pipe between the two sides of a cross-language contract
//// (robot-docs/testing.md#cross-language-contracts). Each message is one
//// JSON object behind a 4-byte length, which an Erlang port with
//// `{packet, 4}` frames for us. A request is `{"contract", "op", "cases"}`
//// and its answer `{"results": [...]}`, one result per case.
////
//// `start` runs `test/contract/peer.py`, the Python side, once for a whole
//// run. `serve` answers the Python side's batches from this VM on the two
//// descriptors `test/contract/support.py` passes in `ALBEDO_CONTRACT_FDS`.

import albedo_env
import albedo_json
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

pub type Port

/// The Python side of every contract.
pub type Peer {
  Peer(port: Port)
}

/// One operation of one contract on this side: a batch of cases in, one
/// result per case out.
pub type Op {
  Op(contract: String, op: String, run: fn(List(Dynamic)) -> List(Json))
}

/// Starts `test/contract/peer.py` under the interpreter `test/contract/run.py`
/// names in `ALBEDO_CONTRACT_PYTHON`, or `python3`.
pub fn start() -> Peer {
  let python = case albedo_env.lookup("ALBEDO_CONTRACT_PYTHON") {
    Some(path) -> path
    None -> find_executable("python3")
  }
  let script = albedo_env.get("ALBEDO_CONTRACT_PEER")
  let assert True = script != ""
    as "ALBEDO_CONTRACT_PEER must name test/contract/peer.py; run test/contract/run.py"
  Peer(
    open_port(coerce(#(atom.create("spawn_executable"), python)), [
      coerce(atom.create("binary")),
      coerce(#(atom.create("packet"), 4)),
      coerce(atom.create("exit_status")),
      coerce(atom.create("use_stdio")),
      coerce(#(atom.create("args"), [script])),
    ]),
  )
}

/// The Python side's results for a batch, in case order.
pub fn call(
  peer: Peer,
  contract: String,
  op: String,
  cases: List(Json),
) -> List(Dynamic) {
  let request =
    json.object([
      #("contract", json.string(contract)),
      #("op", json.string(op)),
      #("cases", json.preprocessed_array(cases)),
    ])
  port_command(peer.port, <<json.to_string(request):utf8>>)
  let answer = receive(peer.port)
  case decode.run(answer, decode.at(["results"], decode.list(decode.dynamic))) {
    Ok(results) -> results
    Error(_) ->
      panic as {
        "the Python contract peer failed: "
        <> result.unwrap(
          decode.run(answer, decode.at(["error"], decode.string)),
          albedo_json.encode(answer),
        )
      }
  }
}

pub fn stop(peer: Peer) -> Nil {
  port_close(peer.port)
  Nil
}

fn receive(port: Port) -> Dynamic {
  // Only this port's messages: an op that runs a program through a port of
  // its own can leave that port's last messages behind.
  let selector =
    process.new_selector()
    |> process.select_record(tag: port, fields: 1, mapping: fn(m) { m })
  let message = case process.selector_receive(selector, 600_000) {
    Ok(message) -> message
    Error(Nil) ->
      panic as "the Python contract peer did not answer in 10 minutes"
  }
  let data = {
    use from <- decode.field(0, decode.dynamic)
    use tag <- decode.subfield([1, 0], atom.decoder())
    use body <- decode.subfield([1, 1], decode.dynamic)
    decode.success(#(from, tag, body))
  }
  let port_dynamic: Dynamic = coerce(port)
  case decode.run(message, data) {
    Ok(#(from, tag, body)) if from == port_dynamic ->
      case atom.to_string(tag), decode.run(body, decode.bit_array) {
        "data", Ok(bytes) -> {
          let assert Ok(answer) = albedo_json.decode(bytes)
            as "the contract peer wrote invalid JSON"
          answer
        }
        "exit_status", _ ->
          panic as {
            "the Python contract peer exited with status "
            <> string.inspect(body)
          }
        _, _ -> receive(port)
      }
    _ -> receive(port)
  }
}

/// Answers batches from the Python side until it closes the pipe.
pub fn serve(ops: List(Op)) -> Nil {
  let assert [Ok(input), Ok(output)] =
    string.split(albedo_env.get("ALBEDO_CONTRACT_FDS"), ",")
    |> list.map(int.parse)
    as "ALBEDO_CONTRACT_FDS must name the request and answer descriptors"
  let port =
    open_port(coerce(#(atom.create("fd"), input, output)), [
      coerce(atom.create("binary")),
      coerce(#(atom.create("packet"), 4)),
      coerce(atom.create("eof")),
    ])
  serve_loop(port, ops)
}

fn serve_loop(port: Port, ops: List(Op)) -> Nil {
  // Only this port's messages: an op that runs a program through a port of
  // its own can leave that port's last messages behind.
  let selector =
    process.new_selector()
    |> process.select_record(tag: port, fields: 1, mapping: fn(m) { m })
  let message = process.selector_receive_forever(selector)
  let request = {
    use contract <- decode.field("contract", decode.string)
    use op <- decode.field("op", decode.string)
    use cases <- decode.field("cases", decode.list(decode.dynamic))
    decode.success(#(contract, op, cases))
  }
  let data = {
    use tag <- decode.subfield([1, 0], atom.decoder())
    use body <- decode.subfield([1, 1], decode.bit_array)
    decode.success(#(tag, body))
  }
  case decode.run(message, data) {
    Ok(#(tag, body)) ->
      case atom.to_string(tag) {
        "data" -> {
          let answer = case albedo_json.decode(body) {
            Ok(value) ->
              case decode.run(value, request) {
                Ok(#(contract, op, cases)) -> answer(ops, contract, op, cases)
                Error(_) -> failure("malformed request")
              }
            Error(_) -> failure("request is not JSON")
          }
          port_command(port, <<json.to_string(answer):utf8>>)
          serve_loop(port, ops)
        }
        _ -> serve_loop(port, ops)
      }
    // `{Port, eof}`: the Python side is done.
    Error(_) -> Nil
  }
}

fn answer(
  ops: List(Op),
  contract: String,
  op: String,
  cases: List(Dynamic),
) -> Json {
  case list.find(ops, fn(o) { o.contract == contract && o.op == op }) {
    Ok(found) ->
      json.object([#("results", json.preprocessed_array(found.run(cases)))])
    Error(Nil) -> failure("no operation " <> contract <> "." <> op)
  }
}

fn failure(text: String) -> Json {
  json.object([#("error", json.string(text))])
}

fn find_executable(name: String) -> String {
  case os_find_executable(charlist(name)) {
    Ok(path) -> path
    Error(_) -> panic as { name <> " is not on PATH" }
  }
}

fn os_find_executable(name: Dynamic) -> Result(String, Nil) {
  let found = erlang_find_executable(name)
  case decode.run(found, decode.bool) {
    Ok(False) -> Error(Nil)
    _ -> Ok(characters_to_binary(found))
  }
}

@external(erlang, "erlang", "open_port")
fn open_port(name: Dynamic, options: List(Dynamic)) -> Port

@external(erlang, "erlang", "port_command")
fn port_command_raw(port: Port, data: BitArray) -> Bool

fn port_command(port: Port, data: BitArray) -> Nil {
  let _ = port_command_raw(port, data)
  Nil
}

@external(erlang, "erlang", "port_close")
fn port_close(port: Port) -> Bool

@external(erlang, "os", "find_executable")
fn erlang_find_executable(name: Dynamic) -> Dynamic

@external(erlang, "unicode", "characters_to_list")
fn charlist(text: String) -> Dynamic

@external(erlang, "unicode", "characters_to_binary")
fn characters_to_binary(data: Dynamic) -> String

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b
