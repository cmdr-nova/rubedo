//// Scheduler and runtime death lose prepared resources in ways no daemon
//// request can time: a composition worker killed between allocation and
//// delivery, a runtime killed with a result queued, a reload application
//// killed mid-rebind. These tests drive the real runtime actor with a
//// synthetic owned extension on the real worker helper and assert that the
//// resource process itself ends, or survives, as the ownership contract
//// requires. E2E cannot kill the runtime or a scheduler worker at a gate.

import albedo/harness/extension
import albedo/harness/extension/selection
import albedo/harness/extension/worker
import albedo/harness/extensions
import albedo/harness/extensions/python/kernel as python
import albedo/harness/protect
import albedo/harness/runtime
import albedo/harness/runtime/state as runtime_state
import albedo/harness/tool
import gleam/dynamic/decode
import gleam/erlang/process.{type Pid, type Subject}
import gleam/erlang/reference
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleeunit/should
import harness/session_fixture

@external(erlang, "albedo_runtime_test_support", "temporary_workspace")
fn temporary_workspace() -> String

@external(erlang, "albedo_runtime_test_support", "cleanup_workspace")
fn cleanup_workspace(path: String) -> Nil

@external(erlang, "albedo_runtime_ownership_test_support", "suspend")
fn suspend(pid: Pid) -> Nil

@external(erlang, "albedo_runtime_ownership_test_support", "resume")
fn resume(pid: Pid) -> Nil

@external(erlang, "albedo_runtime_ownership_test_support", "kernel_pid")
fn kernel_pid(session: runtime.Session) -> Pid

@external(erlang, "albedo_runtime_ownership_test_support", "rebind_caller")
fn rebind_caller(kernel: Pid) -> Pid

@external(erlang, "albedo_runtime_ownership_test_support", "release_and_await_finished")
fn release_and_await_finished(
  worker: Pid,
  runtime: Pid,
  release: fn() -> Nil,
) -> Nil

@external(erlang, "albedo_runtime_ownership_test_support", "with_runtime_cleanup")
fn with_runtime_cleanup(runtime: Pid, workspace: String, run: fn() -> a) -> a

/// What a preparation reports to the test: the resource process an owned
/// plugin started, the preparation process that started it, and each time a
/// gated callback reaches its gate.
type Note {
  Started(label: String, preparer: Pid, resource: Pid)
  Entered(label: String)
}

fn answering(name: String) -> extension.Tool {
  tool.text(
    name,
    "answers",
    False,
    [],
    [],
    decode.success(Nil),
    "usage",
    fn(_, _) { Ok("answered") },
  )
}

/// An owned extension on the real worker helper. Its resource is the worker
/// process itself, named by its inbox. When `gate` is given, preparation
/// reports the resource and then waits at the gate before returning.
fn owned(
  label: String,
  notes: Subject(Note),
  gate: Option(Subject(Nil)),
) -> extension.Extension {
  extension.Extension(
    label,
    "owned resource under test",
    [],
    [
      extension.OwnedManagedPlugin(fn(owner, _ledger, _session, _workspace) {
        use started <- result.map(
          worker.start(owner, serve, 5000)
          |> result.replace_error("the owned worker did not start"),
        )
        let assert Ok(resource) = process.subject_owner(started.inbox)
        process.send(notes, Started(label, process.self(), resource))
        case gate {
          Some(release) -> {
            let _ = process.receive(release, 20_000)
            Nil
          }
          None -> Nil
        }
        Some(extension.owned(
          extension.Managed(..extension.empty(), tools: [answering(label)]),
          started.adopt,
          started.close,
        ))
      }),
    ],
    extension.no_initialise,
  )
}

fn serve(running: worker.Running(Nil)) -> Nil {
  case worker.receive(running) {
    Ok(_) -> serve(running)
    Error(Nil) -> Nil
  }
}

/// An extension whose context load waits at a gate, so composition is still
/// under way after an earlier extension has prepared its resource.
fn context_gate(
  label: String,
  notes: Subject(Note),
  release: Subject(Nil),
) -> extension.Extension {
  extension.Extension(
    label,
    "gated context",
    [],
    [
      extension.ContextPlugin(fn(_) {
        process.send(notes, Entered(label))
        let _ = process.receive(release, 20_000)
        Ok("")
      }),
    ],
    extension.no_initialise,
  )
}

fn broken(label: String) -> extension.Extension {
  extension.Extension(
    label,
    "refuses to prepare",
    [],
    [
      extension.OwnedManagedPlugin(fn(_, _, _, _) { Error("prepare refused") }),
    ],
    extension.no_initialise,
  )
}

fn host(
  installed: List(extension.Extension),
  default_enabled: List(String),
) -> runtime.Runtime {
  let assert Ok(host) =
    runtime.start_with_config(
      ":memory:",
      extensions.Config(installed, default_enabled),
    )
  session_fixture.initialise(host)
  host
}

/// Start a runtime the test may kill. Actor startup links the runtime to
/// its starter, so an unlinked starter that exits normally leaves the test
/// unlinked and free to kill the runtime.
fn killable_host(
  installed: List(extension.Extension),
  default_enabled: List(String),
) -> runtime.Runtime {
  let reply = process.new_subject()
  process.spawn_unlinked(fn() {
    process.send(reply, host(installed, default_enabled))
  })
  let assert Ok(host) = process.receive(reply, 10_000)
  host
}

fn runtime_pid(host: runtime.Runtime) -> Pid {
  let assert Ok(pid) = process.subject_owner(host.subject)
  pid
}

fn await_started(notes: Subject(Note)) -> #(String, Pid, Pid) {
  let assert Ok(Started(label, preparer, resource)) =
    process.receive(notes, 10_000)
  #(label, preparer, resource)
}

fn await_entered(notes: Subject(Note), label: String) -> Nil {
  let assert Ok(Entered(entered)) = process.receive(notes, 10_000)
  entered |> should.equal(label)
}

fn await_down(pid: Pid) -> Nil {
  let monitor = process.monitor(pid)
  let assert Ok(Nil) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(10_000)
  Nil
}

fn prepare_async(
  host: runtime.Runtime,
  id: String,
  workspace: String,
  reply: Subject(Result(runtime.Prepared, python.Error)),
) -> Nil {
  runtime.prepare_session_async(host, id, workspace, fn(outcome) {
    process.send(reply, outcome)
  })
}

/// First probe window: the runtime dies after one plugin's resource exists
/// and while the next plugin is still preparing. The resource watches the
/// runtime from birth, so it ends without its handle reaching the runtime
/// and without the preparation worker exiting first.
pub fn runtime_killed_during_preparation_ends_the_owned_resource_test() -> Nil {
  let workspace = temporary_workspace()
  let notes = process.new_subject()
  let release = process.new_subject()
  let host =
    killable_host(
      [owned("owned-a", notes, None), context_gate("gated", notes, release)],
      ["owned-a", "gated"],
    )
  session_fixture.create(host, "victim", workspace)
  let reply = process.new_subject()
  prepare_async(host, "victim", workspace, reply)
  let #(_, preparer, resource) = await_started(notes)
  await_entered(notes, "gated")
  process.kill(runtime_pid(host))
  await_down(resource)
  // The preparation worker was still at its gate when the resource ended.
  process.is_alive(preparer) |> should.be_true
  process.send(release, Nil)
  await_down(preparer)
  cleanup_workspace(workspace)
}

/// Second probe window: the worker has computed, sent its result, and waits
/// for settlement while the runtime cannot receive. Killing the runtime
/// then ends both the worker and its unadopted resource.
pub fn runtime_killed_with_a_queued_result_ends_worker_and_resource_test() -> Nil {
  let workspace = temporary_workspace()
  let notes = process.new_subject()
  let gate = process.new_subject()
  let host = killable_host([owned("owned-a", notes, Some(gate))], ["owned-a"])
  use <- with_runtime_cleanup(runtime_pid(host), workspace)
  session_fixture.create(host, "queued", workspace)
  let reply = process.new_subject()
  prepare_async(host, "queued", workspace, reply)
  let #(_, worker, resource) = await_started(notes)
  // The worker is admitted and preparing. From here the runtime handles
  // nothing until the test kills it, so the finished result stays queued.
  suspend(runtime_pid(host))
  release_and_await_finished(worker, runtime_pid(host), fn() {
    process.send(gate, Nil)
  })
  process.is_alive(resource) |> should.be_true
  process.is_alive(worker) |> should.be_true
  process.kill(runtime_pid(host))
  await_down(resource)
  await_down(worker)
}

/// The preparation worker is killed after its first plugin started a
/// resource and the second is still preparing. The resource ends with its
/// preparer, the waiting command fails, the scheduler admits new work, and
/// a normal stop still completes.
pub fn killed_compose_worker_fails_waiters_and_frees_the_scheduler_test() -> Nil {
  let workspace = temporary_workspace()
  let notes = process.new_subject()
  let release = process.new_subject()
  let host =
    host(
      [owned("owned-a", notes, None), context_gate("gated", notes, release)],
      ["owned-a", "gated"],
    )
  session_fixture.create(host, "lost", workspace)
  let reply = process.new_subject()
  prepare_async(host, "lost", workspace, reply)
  let #(_, worker, resource) = await_started(notes)
  await_entered(notes, "gated")
  process.kill(worker)
  await_down(resource)
  let assert Ok(Error(_)) = process.receive(reply, 10_000)
  // The scheduler has its slot back: another session composes and answers.
  session_fixture.create(host, "next", workspace)
  let second = process.new_subject()
  prepare_async(host, "next", workspace, second)
  let #(_, _, second_resource) = await_started(notes)
  await_entered(notes, "gated")
  process.send(release, Nil)
  let assert Ok(Ok(_)) = process.receive(second, 10_000)
  runtime.stop(host)
  await_down(second_resource)
  cleanup_workspace(workspace)
}

/// A finished result the runtime has already settled, or never tracked,
/// must not be handled twice. The forged copy below carries the accepted
/// composition itself: handling its payload the stale way would close the
/// live resource.
pub fn duplicate_finished_does_not_close_the_accepted_composition_test() -> Nil {
  let workspace = temporary_workspace()
  let notes = process.new_subject()
  let host = host([owned("owned-a", notes, None)], ["owned-a"])
  session_fixture.create(host, "accepted", workspace)
  let reply = process.new_subject()
  prepare_async(host, "accepted", workspace, reply)
  let #(_, _, resource) = await_started(notes)
  let assert Ok(Ok(prepared)) = process.receive(reply, 10_000)
  let settled = process.new_subject()
  process.send(
    host.subject,
    runtime_state.Finished(
      reference.new(),
      runtime_state.Composed(
        "accepted",
        reference.new(),
        Ok(runtime_state.Cached(
          workspace,
          prepared.composition,
          prepared.instructions,
          prepared.context,
          None,
          None,
        )),
      ),
      settled,
    ),
  )
  // Untracked tickets are still acknowledged, so the sender never waits.
  let assert Ok(Nil) = process.receive(settled, 10_000)
  process.is_alive(resource) |> should.be_true
  let assert Ok(_) = runtime.peek_commands(host, "accepted", workspace)
  runtime.stop(host)
  await_down(resource)
  cleanup_workspace(workspace)
}

/// After adoption the preparer may exit normally and the resource stays;
/// the runtime's own death is what ends it.
pub fn runtime_killed_after_adoption_ends_the_owned_resource_test() -> Nil {
  let workspace = temporary_workspace()
  let notes = process.new_subject()
  let host = killable_host([owned("owned-a", notes, None)], ["owned-a"])
  session_fixture.create(host, "adopted", workspace)
  let reply = process.new_subject()
  prepare_async(host, "adopted", workspace, reply)
  let #(_, preparer, resource) = await_started(notes)
  let assert Ok(Ok(_)) = process.receive(reply, 10_000)
  await_down(preparer)
  process.is_alive(resource) |> should.be_true
  process.kill(runtime_pid(host))
  await_down(resource)
  cleanup_workspace(workspace)
}

/// A reload whose candidate will not prepare keeps the saved desired
/// selection for a retry and keeps the loaded composition working. The
/// candidate's own resource, started before the failure, is closed.
pub fn failed_reload_preparation_keeps_desired_and_loaded_test() -> Nil {
  let workspace = temporary_workspace()
  let notes = process.new_subject()
  let host =
    host([owned("owned-a", notes, None), broken("broken")], ["owned-a"])
  session_fixture.create(host, "reloading", workspace)
  let assert Ok(_) = runtime.peek_commands(host, "reloading", workspace)
  let #(_, _, loaded_resource) = await_started(notes)
  let assert runtime_state.ApplyFailed(_, _) =
    runtime.apply_change(
      host,
      "reloading",
      workspace,
      selection.SetSession("broken", True),
    )
  // The candidate prepared owned-a again before the failure closed it.
  let #(_, _, candidate_resource) = await_started(notes)
  await_down(candidate_resource)
  process.is_alive(loaded_resource) |> should.be_true
  let assert Ok(overrides) =
    selection.overrides(runtime.ledger(host), "reloading")
  list.contains(overrides, #("broken", True)) |> should.be_true
  // The loaded composition is the one already prepared, not a rebuild.
  let assert Ok(_) = runtime.peek_commands(host, "reloading", workspace)
  process.receive(notes, 0) |> should.equal(Error(Nil))
  runtime.stop(host)
  await_down(loaded_resource)
  cleanup_workspace(workspace)
}

/// The reload application worker is killed while its rebind waits on the
/// kernel. The adopted candidate becomes the loaded composition, the old
/// kernel is stopped and recorded as stopped, and the old composition is
/// closed once that stop confirms. No state pairs the old cache with the
/// candidate's routes.
pub fn killed_reload_application_publishes_the_candidate_test() -> Nil {
  let workspace = temporary_workspace()
  let notes = process.new_subject()
  let host =
    host([owned("owned-a", notes, None), owned("owned-b", notes, None)], [
      "owned-a",
    ])
  session_fixture.create(host, "applying", workspace)
  let assert Ok(session) = runtime.open_session(host, "applying", workspace)
  let #(_, _, loaded_resource) = await_started(notes)
  let kernel = kernel_pid(session)
  suspend(kernel)
  let reply = process.new_subject()
  process.spawn_unlinked(fn() {
    process.send(
      reply,
      runtime.apply_change(
        host,
        "applying",
        workspace,
        selection.SetSession("owned-b", True),
      ),
    )
  })
  // The candidate composes and is adopted before the application starts.
  let #(_, _, candidate_a) = await_started(notes)
  let #(_, _, candidate_b) = await_started(notes)
  let worker = rebind_caller(kernel)
  process.kill(worker)
  let assert Ok(runtime_state.ApplyFailed(None, _)) =
    process.receive(reply, 30_000)
  resume(kernel)
  // The reconciliation stop closes the old composition after the kernel.
  await_down(loaded_resource)
  process.is_alive(candidate_a) |> should.be_true
  process.is_alive(candidate_b) |> should.be_true
  let assert Ok(loaded) =
    runtime.observe_loaded(host, "applying", waiting: 5000)
  loaded.kernel |> should.equal(None)
  // The loaded composition is the candidate: both tools, no kernel yet.
  let prepared_reply = process.new_subject()
  prepare_async(host, "applying", workspace, prepared_reply)
  let assert Ok(Ok(prepared)) = process.receive(prepared_reply, 10_000)
  runtime.tools(prepared)
  |> list.map(fn(tool) { tool.name })
  |> should.equal(["owned-a", "owned-b"])
  // It boots a fresh kernel on the candidate instead of reviving the old.
  let assert Ok(reopened) = runtime.open_session(host, "applying", workspace)
  runtime.alive(reopened) |> should.be_true
  runtime.stop(host)
  await_down(candidate_a)
  await_down(candidate_b)
  cleanup_workspace(workspace)
}

/// The application has already rebound the kernel, but its result is queued
/// when the runtime dies. The reporting worker must retire that kernel and
/// candidate instead of waiting for an acknowledgment from a dead owner.
pub fn runtime_killed_with_a_queued_reload_result_retires_the_kernel_test() -> Nil {
  let workspace = temporary_workspace()
  let notes = process.new_subject()
  let host =
    killable_host(
      [owned("owned-a", notes, None), owned("owned-b", notes, None)],
      ["owned-a"],
    )
  use <- with_runtime_cleanup(runtime_pid(host), workspace)
  session_fixture.create(host, "orphaned-reload", workspace)
  let assert Ok(session) =
    runtime.open_session(host, "orphaned-reload", workspace)
  let #(_, _, loaded_resource) = await_started(notes)
  let kernel = kernel_pid(session)
  suspend(kernel)
  process.spawn_unlinked(fn() {
    // The public call may fail on owner death before the orphan sends its
    // reply. The resource assertions below establish the cleanup outcome.
    let _ =
      protect.attempt(fn() {
        runtime.apply_change(
          host,
          "orphaned-reload",
          workspace,
          selection.SetSession("owned-b", True),
        )
      })
    Nil
  })
  let #(_, _, candidate_a) = await_started(notes)
  let #(_, _, candidate_b) = await_started(notes)
  let worker = rebind_caller(kernel)
  suspend(runtime_pid(host))
  release_and_await_finished(worker, runtime_pid(host), fn() { resume(kernel) })
  process.kill(runtime_pid(host))
  await_down(worker)
  await_down(kernel)
  await_down(loaded_resource)
  await_down(candidate_a)
  await_down(candidate_b)
}

/// Without any fault, preparation resources survive the kernel leaving and
/// coming back, and end when their composition is forgotten or the runtime
/// stops.
pub fn release_reset_reopen_forget_and_stop_close_at_the_right_time_test() -> Nil {
  let workspace = temporary_workspace()
  let notes = process.new_subject()
  let host = host([owned("owned-a", notes, None)], ["owned-a"])
  session_fixture.create(host, "steady", workspace)
  let assert Ok(_) = runtime.open_session(host, "steady", workspace)
  let #(_, _, resource) = await_started(notes)
  runtime.reset_session(host, "steady")
  process.is_alive(resource) |> should.be_true
  let assert Ok(reopened) = runtime.open_session(host, "steady", workspace)
  runtime.alive(reopened) |> should.be_true
  process.is_alive(resource) |> should.be_true
  // Neither the reset nor the reopen composed the session again.
  process.receive(notes, 0) |> should.equal(Error(Nil))
  runtime.forget_session(host, "steady")
  await_down(resource)
  // A later session composes fresh resources; stopping the runtime ends
  // those through the same close.
  session_fixture.create(host, "second", workspace)
  let assert Ok(_) = runtime.peek_commands(host, "second", workspace)
  let #(_, _, second_resource) = await_started(notes)
  runtime.stop(host)
  await_down(second_resource)
  cleanup_workspace(workspace)
}

@external(erlang, "albedo_runtime_ownership_test_support", "unknown_spare_budget")
fn unknown_spare_budget() -> Nil

pub fn an_unknown_spare_allocation_retains_budget_without_blocking_stop_test() -> Nil {
  unknown_spare_budget()
}
