import albedo_clock
import albedo_ext_photon/config
import albedo_ext_photon/delivery
import albedo_ext_photon/ledger.{type Pair}
import albedo_http/route
import albedo_ports
import albedo_process/actor_call
import albedo_sdk/extension
import albedo_sdk/helper_port
import albedo_sdk/host_resources
import albedo_sdk/network
import gleam/bool
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/io
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result

pub opaque type Manager {
  Manager(name: process.Name(Message))
}

pub fn new() -> Manager {
  Manager(process.new_name("albedo_photon_manager"))
}

pub opaque type Message {
  Tick
  Line(generation: Int, line: String)
  Lookup(pair: Pair, reply: Subject(Option(helper_port.Helper)))
}

type State {
  State(
    host: extension.Startup,
    pair: Option(Pair),
    ready: Bool,
    sender: Option(process.Pid),
    self: Subject(Message),
    generation: Int,
    helper: Option(helper_port.Helper),
  )
}

pub fn start(
  manager: Manager,
  host: extension.Startup,
) -> Result(actor.Started(Subject(Message)), actor.StartError) {
  actor.new_with_initialiser(5000, fn(self) {
    process.send(self, Tick)
    Ok(
      actor.initialised(State(host, None, False, None, self, 0, None))
      |> actor.returning(self),
    )
  })
  |> actor.named(manager.name)
  |> actor.on_message(handle)
  |> actor.start
}

pub fn connected(
  manager: Manager,
  pair: Pair,
) -> Result(helper_port.Helper, String) {
  actor_call.try_call(process.named_subject(manager.name), 5000, Lookup(pair, _))
  |> result.replace_error("Photon manager is unavailable")
  |> result.try(fn(helper) {
    option.to_result(helper, "Photon is disconnected")
  })
}

fn disconnect(state: State) -> State {
  case state.helper {
    Some(port) -> helper_port.close(port)
    None -> Nil
  }
  State(..state, helper: None, ready: False)
}

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    Lookup(pair, reply) -> {
      let available =
        state.ready
        && state.pair == Some(pair)
        && configured(state.host, pair)
        && option.map(state.helper, fn(h) {
          process.is_alive(helper_port.pid(h))
        })
        == Some(True)
      process.send(reply, case available {
        True -> state.helper
        False -> None
      })
      actor.continue(state)
    }
    Tick -> {
      albedo_clock.send_after(state.self, 1500, Tick)
      let pair = case state.host.selection.enabled_by_default("photon") {
        True -> config.pair()
        False -> None
      }
      let state = case pair == state.pair {
        True -> state
        False -> State(..disconnect(state), pair:)
      }
      actor.continue(case pair {
        None -> state
        Some(current) -> reconcile(state, current)
      })
    }
    Line(generation, line) -> {
      let next = case state.pair, state.helper {
        Some(pair), Some(port) if generation == state.generation -> {
          handle_line(state, pair, port, line)
        }
        _, _ -> state
      }
      actor.continue(next)
    }
  }
}

fn handle_line(
  state: State,
  pair: Pair,
  helper: helper_port.Helper,
  line: String,
) -> State {
  use <- bool.lazy_guard(!configured(state.host, pair), fn() {
    disconnect(state)
  })
  case json.parse(line, decode.field("type", decode.string, decode.success)) {
    Ok("ready") -> State(..state, ready: True)
    Ok("event") ->
      case accept(state, pair, line) {
        Ok(sequence) -> {
          helper_port.notify(helper, [
            #("op", json.string("ack")),
            #("sequence", json.int(sequence)),
          ])
          state
        }
        Error(_) -> disconnect(state)
      }
    _ -> disconnect(state)
  }
}

fn reconcile(state: State, pair: Pair) -> State {
  case permitted(state.host, pair), state.helper {
    False, _ -> disconnect(state)
    True, None -> connect(state, pair)
    True, Some(helper) ->
      case process.is_alive(helper_port.pid(helper)) {
        False -> disconnect(state)
        True -> drain(state, pair, helper)
      }
  }
}

fn drain(state: State, pair: Pair, helper: helper_port.Helper) -> State {
  use <- bool.guard(!state.ready, state)
  case ledger.take_read(state.host.storage, pair) {
    Ok(True) -> helper_port.notify(helper, [#("op", json.string("read"))])
    _ -> Nil
  }
  use <- bool.guard(
    option.map(state.sender, process.is_alive) == Some(True),
    state,
  )
  case ledger.claim_queued(state.host.storage, pair) {
    Ok(Some(#(guid, text))) -> {
      let db = state.host.storage
      let pid =
        process.spawn(fn() {
          // An automatic answer arrives as a regular message; see docs/photon.md.
          case delivery.send_reserved(db, pair, helper, guid, text, False) {
            Ok(_) -> Nil
            Error(reason) ->
              io.println_error("photon: automatic reply: " <> reason)
          }
        })
      State(..state, sender: Some(pid))
    }
    _ -> state
  }
}

fn connect(state: State, pair: Pair) -> State {
  let generation = state.generation + 1
  let opened = {
    use after <- result.try(ledger.cursor(state.host.storage, pair))
    use helper <- result.map(
      helper_port.open(
        host_resources.PythonScript(
          "albedo_photon.py",
          "photon-bridge",
          config.environment(pair),
          [
            albedo_ports.Line(65_536),
          ],
        ),
        fn(line) { process.send(state.self, Line(generation, line)) },
      ),
    )
    helper_port.notify(helper, [
      #("op", json.string("start")),
      #("sequence", json.nullable(after, json.int)),
    ])
    helper
  }
  State(..state, generation:, helper: option.from_result(opened), ready: False)
}

fn accept(state: State, pair: Pair, line: String) -> Result(Int, String) {
  use #(sequence, message) <- result.try(
    json.parse(line, {
      use kind <- decode.field("type", decode.string)
      use sequence <- decode.field("sequence", decode.int)
      use message <- decode.field(
        "message",
        decode.optional({
          use guid <- decode.field("guid", decode.string)
          use text <- decode.field("text", decode.string)
          use images <- decode.optional_field(
            "images",
            [],
            decode.list(decode.string),
          )
          decode.success(ledger.Text(guid, text, images))
        }),
      )
      case kind == "event" && sequence >= 0 {
        True -> decode.success(#(sequence, message))
        False -> decode.failure(#(0, None), "Photon event")
      }
    })
    |> result.replace_error("invalid photon event"),
  )
  ledger.receive_event(
    state.host.storage,
    state.host.inbox,
    pair,
    sequence,
    message,
  )
  |> result.replace(sequence)
}

fn configured(host: extension.Startup, pair: Pair) -> Bool {
  config.pair() == Some(pair)
  && host.selection.enabled_by_default("photon")
  && permitted(host, pair)
}

fn permitted(host: extension.Startup, pair: Pair) -> Bool {
  host.selection.session_allows(host.storage, pair.session, "photon")
  && ledger.active(host.storage, pair)
  && network.resolve(network.Extension("photon")) == Ok(route.Direct)
}
