//// Which owned resources a runtime keeps, against a model of retained
//// compositions.
////
//// Defects: a reset that closes a composition it should keep, or a forget
//// that leaves one running; a preparation that composes again (a second
//// resource) for a session the runtime still holds, or reuses one a forget
//// closed; a stop that leaves a resource running. The resource is the real
//// worker helper an owned extension starts, so "alive" is the process
//// itself. runtime_ownership_test keeps the kill points a sequence cannot
//// reach (a runtime or composition worker killed at a gate).

import albedo/composition/extensions
import albedo/runtime
import albedo/session/session_fixture
import albedo/support/scratch
import albedo_property
import albedo_sdk/extension
import albedo_sdk/tool
import albedo_sdk/worker
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/option.{Some}
import gleam/result
import gleam/string
import qcheck.{type Generator}

type Op {
  Prepare(session: Int)
  Reset(session: Int)
  Forget(session: Int)
}

fn op() -> Generator(Op) {
  let session = qcheck.bounded_int(0, 1)
  qcheck.from_generators(qcheck.map(session, Prepare), [
    qcheck.map(session, Prepare),
    qcheck.map(session, Reset),
    qcheck.map(session, Forget),
  ])
}

fn session_id(n: Int) -> String {
  "owned-session-" <> int.to_string(n)
}

/// The owned extension: each composition starts one worker and reports it.
fn owned(notes: Subject(Pid)) -> extension.Extension {
  extension.Extension(
    "owned-model",
    "an owned resource per composition",
    [],
    [
      extension.OwnedManagedPlugin(fn(preparation) {
        use started <- result.map(
          worker.start(preparation.owner, serve, 5000)
          |> result.replace_error("the owned worker did not start"),
        )
        let assert Ok(resource) = process.subject_owner(started.inbox)
        process.send(notes, resource)
        Some(extension.owned(
          extension.Managed(..extension.empty(), tools: [
            tool.text(
              "owned_model",
              "answers",
              False,
              [],
              [],
              decode.success(Nil),
              "usage",
              fn(_, _) { Ok("answered") },
            ),
          ]),
          started.adopt,
          started.close,
        ))
      }),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn serve(running: worker.Running(Nil)) -> Nil {
  case worker.receive(running) {
    Ok(_) -> serve(running)
    Error(Nil) -> Nil
  }
}

fn await_down(pid: Pid) -> Bool {
  let monitor = process.monitor(pid)
  let down =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(10_000)
  down == Ok(Nil)
}

/// The model: the resource each session's retained composition holds.
/// `None` in the dict means not composed.
fn step(model: Dict(Int, Bool), op: Op) -> #(Dict(Int, Bool), Bool) {
  // #(next, whether this op composes a new resource)
  case op {
    Prepare(s) ->
      case dict.get(model, s) {
        Ok(True) -> #(model, False)
        _ -> #(dict.insert(model, s, True), True)
      }
    // A reset retires the kernel and keeps the composition.
    Reset(_) -> #(model, False)
    Forget(s) -> #(dict.delete(model, s), False)
  }
}

pub fn owned_resources_follow_retained_compositions_test_() -> albedo_property.Timed {
  use <- albedo_property.within(300)
  use ops <- albedo_property.run(
    25,
    qcheck.generic_list(op(), qcheck.bounded_int(2, 12)),
  )
  let workspace = scratch.directory("runtime-workspace-")
  let notes = process.new_subject()
  let assert Ok(host) =
    runtime.start_with_config(
      ":memory:",
      extensions.Config([owned(notes)], ["owned-model"]),
    )
  session_fixture.initialise(host)
  session_fixture.create(host, session_id(0), workspace)
  session_fixture.create(host, session_id(1), workspace)
  let #(_, resources) =
    list.fold(ops, #(dict.new(), dict.new()), fn(state, op) {
      let #(model, resources) = state
      let #(next, composes) = step(model, op)
      let resources = case op {
        Prepare(s) ->
          prepare_resource(host, workspace, notes, resources, s, composes)
        Reset(s) -> {
          runtime.reset_session(host, session_id(s))
          resources
        }
        Forget(s) -> forget_resource(host, resources, s, ops)
      }
      // No op composes a resource the model did not expect.
      assert process.receive(notes, 0) == Error(Nil)
        as { "an extra composition after " <> string.inspect(op) }
      dict.each(resources, fn(_, resource) {
        assert process.is_alive(resource)
          as { "a retained resource ended after " <> string.inspect(op) }
      })
      #(next, resources)
    })
  runtime.stop(host)
  dict.each(resources, fn(_, resource) {
    assert await_down(resource)
  })
  scratch.cleanup(workspace)
}

fn prepare_resource(
  host: runtime.Runtime,
  workspace: String,
  notes: Subject(Pid),
  resources: Dict(Int, Pid),
  s: Int,
  composes: Bool,
) -> Dict(Int, Pid) {
  let assert Ok(_) = runtime.prepare_session(host, session_id(s), workspace)
  case composes {
    True -> {
      let assert Ok(resource) = process.receive(notes, 10_000)
      dict.insert(resources, s, resource)
    }
    False -> resources
  }
}

fn forget_resource(
  host: runtime.Runtime,
  resources: Dict(Int, Pid),
  s: Int,
  ops: List(Op),
) -> Dict(Int, Pid) {
  runtime.forget_session(host, session_id(s))
  case dict.get(resources, s) {
    Ok(resource) -> {
      assert await_down(resource)
        as { "forget left a resource after " <> string.inspect(ops) }
      dict.delete(resources, s)
    }
    Error(Nil) -> resources
  }
}
