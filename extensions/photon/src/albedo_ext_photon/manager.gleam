import albedo_clock
import albedo_env
import albedo_ext_photon/ledger.{type Pair}
import albedo_http/route
import albedo_ports
import albedo_process/actor_call
import albedo_sdk/extension
import albedo_sdk/helper_port
import albedo_sdk/host_resources
import albedo_sdk/network
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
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
  Lookup(reply: Subject(Option(helper_port.Helper)))
}

type State {
  State(
    host: extension.Startup,
    enabled: fn() -> Bool,
    pair: Pair,
    self: Subject(Message),
    generation: Int,
    helper: Option(helper_port.Helper),
  )
}

pub fn start(
  manager: Manager,
  host: extension.Startup,
  pair: Pair,
  enabled: fn() -> Bool,
) -> Result(actor.Started(Subject(Message)), actor.StartError) {
  actor.new_with_initialiser(5000, fn(self) {
    process.send(self, Tick)
    Ok(
      actor.initialised(State(host, enabled, pair, self, 0, None))
      |> actor.returning(self),
    )
  })
  |> actor.named(manager.name)
  |> actor.on_message(handle)
  |> actor.start
}

pub fn connected(manager: Manager) -> Result(helper_port.Helper, String) {
  actor_call.try_call(process.named_subject(manager.name), 5000, Lookup)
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
  State(..state, helper: None)
}

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    Lookup(reply) -> {
      process.send(reply, case online_allowed(state) {
        True -> state.helper
        False -> None
      })
      actor.continue(state)
    }
    Tick -> {
      albedo_clock.send_after(state.self, 2000, Tick)
      case online_allowed(state), state.helper {
        False, _ -> actor.continue(disconnect(state))
        True, Some(port) ->
          case process.is_alive(helper_port.pid(port)) {
            True -> actor.continue(state)
            False -> actor.continue(disconnect(state))
          }
        True, None -> actor.continue(connect(state))
      }
    }
    Line(generation, line) ->
      case state.helper {
        Some(port) if generation == state.generation ->
          case accept(state, line) {
            Ok(sequence) -> {
              helper_port.notify(port, [
                #("op", json.string("ack")),
                #("sequence", json.int(sequence)),
              ])
              actor.continue(state)
            }
            Error(_) -> actor.continue(disconnect(state))
          }
        _ -> actor.continue(state)
      }
  }
}

fn connect(state: State) -> State {
  let generation = state.generation + 1
  let env = [
    #("PHOTON_ADDRESS", state.pair.server),
    #("PHOTON_RECIPIENT", state.pair.recipient),
    #("PHOTON_TOKEN", albedo_env.get("PHOTON_TOKEN")),
    #("ALBEDO_PHOTON_TOKEN_FILE", albedo_env.get("ALBEDO_PHOTON_TOKEN_FILE")),
  ]
  let opened = {
    use after <- result.try(ledger.cursor(state.host.storage, state.pair))
    use helper <- result.map(
      helper_port.open(
        host_resources.PythonScript("albedo_photon.py", "photon-bridge", env, [
          albedo_ports.Line(65_536),
        ]),
        fn(line) { process.send(state.self, Line(generation, line)) },
      ),
    )
    helper_port.notify(helper, [
      #("op", json.string("start")),
      #("sequence", json.nullable(after, json.int)),
    ])
    helper
  }
  State(..state, generation:, helper: option.from_result(opened))
}

fn accept(state: State, line: String) -> Result(Int, String) {
  use #(sequence, message) <- result.try(
    json.parse(line, {
      use kind <- decode.field("type", decode.string)
      use sequence <- decode.field("sequence", decode.int)
      use message <- decode.field(
        "message",
        decode.optional({
          use guid <- decode.field("guid", decode.string)
          use text <- decode.field("text", decode.string)
          decode.success(ledger.Text(guid, text))
        }),
      )
      case kind == "event" && sequence >= 0 {
        True -> decode.success(#(sequence, message))
        False -> decode.failure(#(0, None), "Photon event")
      }
    })
    |> result.replace_error("invalid photon event"),
  )
  case online_allowed(state) {
    True ->
      ledger.receive_event(
        state.host.storage,
        state.host.inbox,
        state.pair,
        sequence,
        message,
      )
      |> result.replace(sequence)
    False -> Error("Photon disabled")
  }
}

fn online_allowed(state: State) -> Bool {
  state.enabled()
  && ledger.active(state.host.storage, state.pair)
  && network.resolve(network.Extension("photon")) == Ok(route.Direct)
}
