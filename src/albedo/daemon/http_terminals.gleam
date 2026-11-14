//// Interactive pseudo-terminal WebSocket attachment and lifecycle routes.

import albedo/clock
import albedo/daemon/conversation
import albedo/daemon/http_api
import albedo/daemon/registry.{type Message}
import albedo/harness/runtime
import albedo/harness/sdk/http_api as sdk_http_api
import gleam/bit_array
import gleam/dynamic/decode
import gleam/erlang/process.{type Pid, type Subject}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import mist

const command_limit = 65_536

pub type Ready {
  TerminalReady(
    id: String,
    cwd: String,
    shell: String,
    cols: Int,
    rows: Int,
    running: Bool,
    exit_code: Option(Int),
    history: BitArray,
  )
}

pub type Event {
  TerminalOutput(BitArray)
  TerminalExited(Int)
  TerminalClosed
  Initial(Result(Ready, String))
  Tick
}

type State {
  State(
    id: String,
    cwd: String,
    shell: String,
    subject: Subject(Event),
    owner: Pid,
  )
}

type Command {
  Ping
  Input(String)
  Resize(Int, Int)
  Signal(Int)
  Restart(Int, Int)
}

@external(erlang, "albedo_terminals", "attach")
fn attach_terminal(
  id: String,
  cwd: String,
  shell: String,
  cols: Int,
  rows: Int,
  restart: Bool,
  notify: fn(Event) -> Nil,
) -> Result(Ready, String)

@external(erlang, "albedo_terminals", "detach")
fn detach_terminal(id: String, caller: Pid) -> Nil

@external(erlang, "albedo_terminals", "input")
fn input_terminal(id: String, bytes: BitArray) -> Nil

@external(erlang, "albedo_terminals", "resize")
fn resize_terminal(id: String, cols: Int, rows: Int) -> Nil

@external(erlang, "albedo_terminals", "signal")
fn signal_terminal(id: String, sig: Int) -> Nil

@external(erlang, "albedo_terminals", "close")
pub fn close_terminal(id: String) -> Nil

@external(erlang, "albedo_terminals", "stop_all")
pub fn stop_all() -> Nil

fn valid_id(id: String) -> Result(String, sdk_http_api.Failure) {
  let size = string.byte_size(id)
  case size >= 1 && size <= 128 && !string.contains(id, "/") {
    True -> Ok(id)
    False -> Error(sdk_http_api.invalid("terminal id must be 1 to 128 bytes"))
  }
}

fn int_param(
  parameters: List(#(String, String)),
  name: String,
  default: Int,
  low: Int,
  high: Int,
) -> Result(Int, sdk_http_api.Failure) {
  case list.key_find(parameters, name) {
    Error(_) -> Ok(default)
    Ok(raw) ->
      case int.parse(raw) {
        Ok(value) if value >= low && value <= high -> Ok(value)
        _ -> Error(sdk_http_api.invalid(name <> " is out of range"))
      }
  }
}

fn resolve_cwd(
  registry: Subject(Message),
  parameters: List(#(String, String)),
) -> String {
  case list.key_find(parameters, "cwd") {
    Ok(cwd) if cwd != "" -> cwd
    _ ->
      case list.key_find(parameters, "session_id") {
        Ok(session_id) if session_id != "" ->
          case registry.host(registry) {
            Ok(host) ->
              case conversation.get(runtime.ledger(host), session_id) {
                Ok(info) -> info.cwd
                Error(_) -> ""
              }
            Error(_) -> ""
          }
        _ -> ""
      }
  }
}

pub fn attach(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
  live: request.Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  let prepared = {
    use id <- result.try(valid_id(id))
    use parameters <- result.try(
      sdk_http_api.parameters(req, [
        "cwd",
        "session_id",
        "cols",
        "rows",
        "restart",
        "shell",
      ]),
    )
    use cols <- result.try(int_param(parameters, "cols", 80, 2, 500))
    use rows <- result.try(int_param(parameters, "rows", 24, 1, 200))
    let restart = case list.key_find(parameters, "restart") {
      Ok("1") | Ok("true") -> True
      _ -> False
    }
    let cwd = resolve_cwd(registry, parameters)
    let shell = list.key_find(parameters, "shell") |> result.unwrap("")
    Ok(#(id, cwd, shell, cols, rows, restart))
  }
  case prepared {
    Error(failure) -> sdk_http_api.fail(failure)
    Ok(#(id, cwd, shell, cols, rows, restart)) ->
      mist.websocket(
        live,
        handle,
        fn(_) {
          let startup = process.new_subject()
          let subject = process.new_subject()
          let owner = process.self()
          let _ = clock.send_after(subject, 15_000, Tick)
          let outcome =
            attach_terminal(id, cwd, shell, cols, rows, restart, fn(event) {
              process.send(subject, event)
            })
          let #(resolved_cwd, resolved_shell) = case outcome {
            Ok(ready) -> #(ready.cwd, ready.shell)
            Error(_) -> #(cwd, shell)
          }
          process.send(startup, Initial(outcome))
          #(
            State(id, resolved_cwd, resolved_shell, subject, owner),
            Some(process.new_selector() |> process.select(startup)),
          )
        },
        fn(state) { detach_terminal(state.id, state.owner) },
      )
  }
}

pub fn delete(
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use id <- result.try(valid_id(id))
    use _ <- result.try(http_api.json_parameters(req, []))
    use _ <- result.try(sdk_http_api.empty_body(req))
    close_terminal(id)
    Ok(sdk_http_api.reply(200, json.object([#("closed", json.string(id))])))
  }
  http_api.answer(outcome)
}

fn send_json(
  connection: mist.WebsocketConnection,
  payload: json.Json,
) -> Result(Nil, Nil) {
  mist.send_text_frame(connection, json.to_string(payload))
  |> result.replace_error(Nil)
}

fn send_ready(
  connection: mist.WebsocketConnection,
  ready: Ready,
) -> Result(Nil, Nil) {
  let state_label = case ready.running {
    True -> "running"
    False -> "exited"
  }
  use _ <- result.try(send_json(
    connection,
    json.object([
      #("type", json.string("ready")),
      #("id", json.string(ready.id)),
      #("cwd", json.string(ready.cwd)),
      #("shell", json.string(ready.shell)),
      #("cols", json.int(ready.cols)),
      #("rows", json.int(ready.rows)),
      #("state", json.string(state_label)),
      #("exit_code", json.nullable(ready.exit_code, json.int)),
      #("history", json.int(bit_array.byte_size(ready.history))),
    ]),
  ))
  use _ <- result.try(case bit_array.byte_size(ready.history) > 0 {
    True ->
      mist.send_binary_frame(connection, ready.history)
      |> result.replace_error(Nil)
    False -> Ok(Nil)
  })
  case ready.running, ready.exit_code {
    False, Some(code) ->
      send_json(
        connection,
        json.object([
          #("type", json.string("exit")),
          #("exit_code", json.int(code)),
        ]),
      )
    _, _ -> Ok(Nil)
  }
}

fn parse_signal(name: String) -> Option(Int) {
  case name {
    "SIGHUP" | "HUP" -> Some(1)
    "SIGINT" | "INT" -> Some(2)
    "SIGQUIT" | "QUIT" -> Some(3)
    "SIGKILL" | "KILL" -> Some(9)
    "SIGTERM" | "TERM" -> Some(15)
    _ -> None
  }
}

fn command_decoder() -> decode.Decoder(Command) {
  use kind <- decode.field("type", decode.string)
  case kind {
    "ping" -> sdk_http_api.object(["type"], decode.success(Ping))
    "input" ->
      sdk_http_api.object(["type", "data"], {
        use data <- decode.field("data", decode.string)
        decode.success(Input(data))
      })
    "resize" ->
      sdk_http_api.object(["type", "cols", "rows"], {
        use cols <- decode.field("cols", decode.int)
        use rows <- decode.field("rows", decode.int)
        decode.success(Resize(cols, rows))
      })
    "signal" ->
      sdk_http_api.object(["type", "signal"], {
        use sig_name <- decode.field("signal", decode.string)
        case parse_signal(sig_name) {
          Some(sig) -> decode.success(Signal(sig))
          None -> decode.failure(Ping, "supported signal")
        }
      })
    "restart" ->
      sdk_http_api.object(["type", "cols", "rows"], {
        use cols <- decode.optional_field("cols", 80, decode.int)
        use rows <- decode.optional_field("rows", 24, decode.int)
        decode.success(Restart(cols, rows))
      })
    _ -> decode.failure(Ping, "terminal command")
  }
}

fn parse_command(text: String) -> Result(Command, sdk_http_api.Failure) {
  case string.byte_size(text) <= command_limit {
    True ->
      sdk_http_api.decode_json(
        bit_array.from_string(text),
        ["type", "data", "cols", "rows", "signal"],
        command_decoder(),
      )
    False -> Error(sdk_http_api.invalid("terminal command exceeds 64 KiB"))
  }
}

fn handle(
  state: State,
  message: mist.WebsocketMessage(Event),
  connection: mist.WebsocketConnection,
) -> mist.Next(State, Event) {
  case message {
    mist.Custom(Initial(Ok(ready))) ->
      case send_ready(connection, ready) {
        Ok(_) ->
          mist.continue(State(..state, cwd: ready.cwd, shell: ready.shell))
          |> mist.with_selector(
            process.new_selector() |> process.select(state.subject),
          )
        Error(_) -> mist.stop()
      }
    mist.Custom(Initial(Error(detail))) -> {
      let _ =
        send_json(
          connection,
          json.object([
            #("type", json.string("error")),
            #("detail", json.string(detail)),
          ]),
        )
      mist.stop()
    }
    mist.Custom(TerminalOutput(bytes)) ->
      case mist.send_binary_frame(connection, bytes) {
        Ok(_) -> mist.continue(state)
        Error(_) -> mist.stop()
      }
    mist.Custom(TerminalExited(code)) ->
      case
        send_json(
          connection,
          json.object([
            #("type", json.string("exit")),
            #("exit_code", json.int(code)),
          ]),
        )
      {
        Ok(_) -> mist.continue(state)
        Error(_) -> mist.stop()
      }
    mist.Custom(TerminalClosed) -> {
      let _ =
        send_json(connection, json.object([#("type", json.string("closed"))]))
      mist.stop()
    }
    mist.Custom(Tick) -> {
      let _ = clock.send_after(state.subject, 15_000, Tick)
      case
        send_json(connection, json.object([#("type", json.string("pong"))]))
      {
        Ok(_) -> mist.continue(state)
        Error(_) -> mist.stop()
      }
    }
    mist.Binary(bytes) -> {
      input_terminal(state.id, bytes)
      mist.continue(state)
    }
    mist.Text(text) ->
      case parse_command(text) {
        Ok(Ping) ->
          case
            send_json(connection, json.object([#("type", json.string("pong"))]))
          {
            Ok(_) -> mist.continue(state)
            Error(_) -> mist.stop()
          }
        Ok(Input(data)) -> {
          input_terminal(state.id, bit_array.from_string(data))
          mist.continue(state)
        }
        Ok(Resize(cols, rows)) -> {
          resize_terminal(state.id, cols, rows)
          mist.continue(state)
        }
        Ok(Signal(sig)) -> {
          signal_terminal(state.id, sig)
          mist.continue(state)
        }
        Ok(Restart(cols, rows)) -> {
          let outcome =
            attach_terminal(
              state.id,
              state.cwd,
              state.shell,
              cols,
              rows,
              True,
              fn(event) { process.send(state.subject, event) },
            )
          case outcome {
            Ok(ready) ->
              case send_ready(connection, ready) {
                Ok(_) ->
                  mist.continue(
                    State(..state, cwd: ready.cwd, shell: ready.shell),
                  )
                Error(_) -> mist.stop()
              }
            Error(detail) -> {
              let _ =
                send_json(
                  connection,
                  json.object([
                    #("type", json.string("error")),
                    #("detail", json.string(detail)),
                  ]),
                )
              mist.continue(state)
            }
          }
        }
        Error(failure) -> {
          let _ =
            send_json(
              connection,
              json.object([
                #("type", json.string("error")),
                #("detail", json.string(failure.detail)),
              ]),
            )
          mist.continue(state)
        }
      }
    mist.Closed | mist.Shutdown -> mist.stop()
  }
}
