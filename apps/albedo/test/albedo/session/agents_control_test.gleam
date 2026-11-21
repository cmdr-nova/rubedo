//// The agents tool's session controls (`albedo_ext_agents`), run in
//// process over a real family store with a coordinator that records what
//// it is asked.

import albedo/composition/extensions
import albedo/history/conversation
import albedo/runtime
import albedo/session/inbox
import albedo/session/session_fixture
import albedo/storage/mail
import albedo/support/scratch
import albedo/workspace/worktree
import albedo_ext_agents/extension as agents_extension
import albedo_model as types
import albedo_sdk/command
import albedo_sdk/extension
import albedo_sdk/host
import albedo_sdk/kernel as sdk_kernel
import albedo_sdk/session_control as control
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/json
import gleam/list
import gleam/option.{None}
import sqlight

/// A cancel on a peer stopped only the peer and answered no sessions, so
/// `cancel()` read False while its turn ran, and `tree=True` left what ran
/// beneath it running. It answers like a child's: what was running, the
/// peer and, with the tree, its children, parents first.
pub fn cancelling_a_peer_answers_and_stops_beneath_it_test() -> Nil {
  let home = scratch.directory("agents-control-")
  let assert Ok(host) =
    runtime.start_with_config(home <> "/albedo.db", extensions.Config([], []))
  session_fixture.initialise(host)
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.create(ledger, info("starter", home))
  let assert Ok(_) = conversation.create(ledger, info("peer", home))
  let assert Ok(_) =
    store.write(ledger, "UPDATE sessions SET started_by=? WHERE id=?", [
      sqlight.text("starter"),
      sqlight.text("peer"),
    ])
  let assert Ok(_) =
    conversation.create_child(
      ledger,
      info("helper", home),
      "peer",
      "helper",
      "",
    )
  let world =
    World(
      host,
      process.new_subject(),
      dict.from_list([#("peer", True), #("helper", True)]),
    )
  let assert Ok(alone) =
    call(world, "starter", "agents.cancel", [
      #("id", json.string("peer")),
      #("tree", json.bool(False)),
    ])
  assert json.to_string(alone) == "[\"peer\"]"
  assert drain(world) == [control.Stop("peer")]
  let assert Ok(tree) =
    call(world, "starter", "agents.cancel", [
      #("id", json.string("peer")),
      #("tree", json.bool(True)),
    ])
  assert json.to_string(tree) == "[\"peer\",\"helper\"]"
  assert drain(world) == [control.Stop("peer"), control.Stop("helper")]
  runtime.stop(host)
}

type World {
  World(
    host: runtime.Runtime,
    asked: Subject(control.Op),
    running: Dict(String, Bool),
  )
}

fn info(id: String, workspace: String) -> session_info.Info {
  session_info.Info(
    id,
    "agent",
    workspace,
    "provider",
    "model",
    types.Responses,
    session_info.Idle,
    None,
    None,
    False,
    None,
  )
}

/// Runs one agents method as `caller`, the way the kernel binding asks it.
fn call(
  world: World,
  caller: String,
  method: String,
  args: List(#(String, json.Json)),
) -> Result(json.Json, #(String, String)) {
  let assert Ok(route) =
    agents_extension.extension().plugins
    |> list.find_map(fn(plugin) {
      case plugin {
        extension.ToolPlugin(routes:, ..) -> list.key_find(routes, "agents")
        _ -> Error(Nil)
      }
    })
  let assert Ok(arguments) =
    json.parse(json.to_string(json.object(args)), decode.dynamic)
  route(context(world, caller), method, arguments)
}

fn context(world: World, caller: String) -> host.Context {
  let running = world.running
  host.Context(
    inbox.extension_inbox(),
    mail.letters(),
    caller,
    "/work",
    [],
    worktree.capability([], []),
    [],
    fn(_) { Nil },
    fn(_, _, _) { Error("no shell output") },
    fn(_, _, _) { Error("no mail") },
    fn(_, _, _) { Ok(None) },
    fn(_, _) { Ok(None) },
    command.Context(fn(_) { Ok(json.null()) }, caller),
    coordinator(world.asked, running),
    sdk_kernel.Resources(recorded: fn(_) { Ok(dict.new()) }),
    worktree.origins(),
    storage.host(runtime.ledger(world.host)),
  )
}

/// A coordinator that records each op and answers as a session in the
/// generated state would.
fn coordinator(
  asked: Subject(control.Op),
  running: Dict(String, Bool),
) -> control.Control {
  fn(op) {
    process.send(asked, op)
    case op {
      control.Stop(session) ->
        Ok(control.Stopped(dict.get(running, session) == Ok(True)))
      control.Close(_) -> Ok(control.Closed)
      control.Switch(_, _, model) -> Ok(control.Switched(model, False))
      control.Running(session) ->
        Ok(control.RunningState(dict.get(running, session) == Ok(True)))
      _ -> Error("not asked of this test")
    }
  }
}

fn drain(world: World) -> List(control.Op) {
  drain_from(world.asked, [])
}

fn drain_from(
  asked: Subject(control.Op),
  got: List(control.Op),
) -> List(control.Op) {
  case process.receive(asked, 0) {
    Ok(op) -> drain_from(asked, [op, ..got])
    Error(Nil) -> list.reverse(got)
  }
}
