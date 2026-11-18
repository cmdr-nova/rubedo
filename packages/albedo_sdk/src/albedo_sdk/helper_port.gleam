//// A trusted helper with line-delimited JSON events and numbered replies.

import albedo_ports
import albedo_sdk/host_resources
import gleam/bit_array
import gleam/bytes_tree
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/port.{type Port}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// A running helper.
pub opaque type Helper {
  Helper(pid: Pid, commands: Subject(Command))
}

type Outcome =
  Result(Dynamic, String)

type Command {
  Call(fields: List(#(String, json.Json)), reply: Subject(Outcome))
  Cancel(reply: Subject(Outcome))
  Notify(List(#(String, json.Json)))
  Close
}

type Event {
  Commanded(Command)
  Ported(albedo_ports.Event)
  OwnerDown
}

type Reader {
  Reader(
    port: Port,
    on_line: fn(String) -> Nil,
    next: Int,
    pending: Dict(Int, Subject(Outcome)),
    partial: List(BitArray),
  )
}

/// How long `open` waits for the port to open.
const open_timeout = 10_000

/// Starts the requested helper under the daemon's trusted environment and
/// answers once the port is open, so a missing python or script is reported
/// instead of a silent exit.
pub fn open(
  request: host_resources.PythonScript,
  on_line: fn(String) -> Nil,
) -> Result(Helper, String) {
  let owner = process.self()
  let opened = process.new_subject()
  let pid =
    process.spawn_unlinked(fn() { start(owner, opened, request, on_line) })
  case process.receive(opened, open_timeout) {
    Ok(Ok(commands)) -> Ok(Helper(pid, commands))
    Ok(Error(reason)) -> Error(reason)
    Error(Nil) -> {
      process.kill(pid)
      Error("the helper process did not start")
    }
  }
}

/// The reader's process, for monitoring.
pub fn pid(helper: Helper) -> Pid {
  helper.pid
}

fn start(
  owner: Pid,
  opened: Subject(Result(Subject(Command), String)),
  request: host_resources.PythonScript,
  on_line: fn(String) -> Nil,
) -> Nil {
  let owner = process.monitor(owner)
  case
    host_resources.open_python(request)
    |> result.map_error(host_resources.describe)
  {
    Error(reason) -> process.send(opened, Error(reason))
    Ok(port) -> {
      let commands = process.new_subject()
      process.send(opened, Ok(commands))
      let selector =
        process.new_selector()
        |> process.select_map(commands, Commanded)
        |> albedo_ports.select(port, Ported)
        |> process.select_specific_monitor(owner, fn(_) { OwnerDown })
      read(selector, Reader(port, on_line, 1, dict.new(), []))
    }
  }
}

fn read(selector: process.Selector(Event), reader: Reader) -> Nil {
  case process.selector_receive_forever(selector) {
    OwnerDown | Commanded(Close) -> shut(reader)
    Commanded(Notify(fields)) -> {
      case command(reader.port, json.to_string(json.object(fields)) <> "\n") {
        Ok(Nil) -> read(selector, reader)
        Error(Nil) -> shut(reader)
      }
    }
    Commanded(Call(fields, reply)) ->
      read(selector, request(reader, fields, reply))
    Commanded(Cancel(reply)) ->
      read(
        selector,
        Reader(
          ..reader,
          pending: dict.filter(reader.pending, fn(_, waiting) {
            waiting != reply
          }),
        ),
      )
    Ported(message) ->
      case message {
        albedo_ports.LineData(chunk, False) ->
          read(selector, Reader(..reader, partial: [chunk, ..reader.partial]))
        albedo_ports.LineData(chunk, True) -> {
          let line = bit_array.concat(list.reverse([chunk, ..reader.partial]))
          read(selector, line_from(Reader(..reader, partial: []), line))
        }
        albedo_ports.Exited(status) -> {
          fail_pending(reader)
          reader.on_line(
            json.to_string(
              json.object([
                #("type", json.string("exited")),
                #("status", json.int(status)),
              ]),
            ),
          )
        }
        _ -> read(selector, reader)
      }
  }
}

fn shut(reader: Reader) -> Nil {
  albedo_ports.close(reader.port)
  fail_pending(reader)
}

fn fail_pending(reader: Reader) -> Nil {
  dict.each(reader.pending, fn(_, reply) {
    process.send(reply, Error("the helper process exited"))
  })
}

type Reply {
  Reply(id: Option(Int), outcome: Outcome)
}

fn reply_decoder() -> decode.Decoder(Reply) {
  use id <- decode.optional_field("id", None, decode.optional(decode.int))
  use ok <- decode.optional_field("ok", False, decode.bool)
  case ok {
    True -> {
      use value <- decode.optional_field("result", null(), decode.dynamic)
      decode.success(Reply(id, Ok(value)))
    }
    False -> {
      use error <- decode.optional_field(
        "error",
        None,
        decode.one_of(decode.optional(decode.string), [decode.success(None)]),
      )
      decode.success(Reply(
        id,
        Error(option.unwrap(error, "the helper process refused the request")),
      ))
    }
  }
}

/// A reply answers its pending request; every other line goes to `on_line`.
fn line_from(reader: Reader, line: BitArray) -> Reader {
  use text <- result_or(bit_array.to_string(line), reader)
  let kind =
    json.parse(text, {
      use kind <- decode.optional_field("type", "", decode.string)
      decode.success(kind)
    })
  case kind {
    Error(_) -> reader
    Ok("reply") ->
      case json.parse(text, reply_decoder()) {
        Ok(Reply(Some(id), outcome)) ->
          case dict.get(reader.pending, id) {
            Ok(waiting) -> {
              process.send(waiting, outcome)
              Reader(..reader, pending: dict.delete(reader.pending, id))
            }
            Error(_) -> reader
          }
        _ -> reader
      }
    Ok(_) -> {
      reader.on_line(text)
      reader
    }
  }
}

/// JSON null as the decoder reads it, for a reply without a result.
fn null() -> Dynamic {
  atom.to_dynamic(atom.create("null"))
}

fn result_or(value: Result(a, e), default: b, next: fn(a) -> b) -> b {
  case value {
    Ok(value) -> next(value)
    Error(_) -> default
  }
}

fn request(
  reader: Reader,
  fields: List(#(String, json.Json)),
  reply: Subject(Outcome),
) -> Reader {
  let id = reader.next
  let line = json.to_string(json.object([#("id", json.int(id)), ..fields]))
  case command(reader.port, line <> "\n") {
    Ok(Nil) ->
      Reader(
        ..reader,
        next: id + 1,
        pending: dict.insert(reader.pending, id, reply),
      )
    Error(Nil) -> {
      process.send(reply, Error("the helper process exited"))
      reader
    }
  }
}

/// A request of `fields` answered by the helper's reply, or why it was not.
/// The caller waits at most `timeout` ms; a dead reader fails at once.
pub fn call(
  helper: Helper,
  fields: List(#(String, json.Json)),
  timeout: Int,
) -> Result(Dynamic, String) {
  let reply = process.new_subject()
  let monitor = process.monitor(helper.pid)
  process.send(helper.commands, Call(fields, reply))
  let selector =
    process.new_selector()
    |> process.select(reply)
    |> process.select_specific_monitor(monitor, fn(_) {
      Error("the helper process is not running")
    })
  case process.selector_receive(selector, timeout) {
    Ok(outcome) -> {
      process.demonitor_process(monitor)
      outcome
    }
    Error(Nil) -> {
      process.demonitor_process(monitor)
      process.send(helper.commands, Cancel(reply))
      let _ = process.receive(reply, 0)
      Error("timed out waiting for the helper process")
    }
  }
}

pub fn close(helper: Helper) -> Nil {
  process.send(helper.commands, Close)
}

/// Writes `data` to the port; an error when the port has closed.
fn command(port: Port, data: String) -> Result(Nil, Nil) {
  albedo_ports.send(port, bytes_tree.from_string(data))
  |> result.replace_error(Nil)
}

pub fn notify(helper: Helper, fields: List(#(String, json.Json))) -> Nil {
  process.send(helper.commands, Notify(fields))
}
