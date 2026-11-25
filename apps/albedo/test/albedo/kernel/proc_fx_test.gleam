//// Regression and property tests for fx-proc: FailedStop dead-driver
//// recovery and split cell-size / timeout_ms validation errors.

import albedo/composition/extensions
import albedo/kernel as python
import albedo/kernel/journal as cells
import albedo/kernel/link
import albedo/kernel/python_tool
import albedo/runtime
import albedo/runtime/kernels
import albedo/runtime/state as runtime_state
import albedo/session/session_fixture
import albedo/storage/core_store
import albedo/support/store_fixture
import albedo/support/scratch
import albedo_model as types
import albedo_property
import albedo_sdk/extension
import albedo_sdk/storage
import albedo_sdk/store
import gleam/dynamic/decode
import gleam/erlang/process.{type Pid}
import gleam/erlang/reference
import gleam/int
import gleam/json
import gleam/option.{None, Some}
import gleam/string
import gleeunit/should
import qcheck

@external(erlang, "sys", "get_state")
fn get_runtime_state(pid: Pid) -> runtime_state.State

fn dead_pid() -> Pid {
  let pid = process.spawn_unlinked(fn() { Nil })
  let monitor = process.monitor(pid)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(5000)
  pid
}

fn memory_host() -> runtime.Runtime {
  let assert Ok(host) =
    runtime.start_with_config(":memory:", extensions.Config([], []))
  session_fixture.initialise(host)
  let assert Ok(_) = store.query(runtime.ledger(host), link.apply)
  host
}

fn tool_context(
  ledger: store.Store,
  session: String,
  call_id: String,
) -> extension.Context {
  extension.Context(
    session:,
    kernel: dead_pid(),
    call_id:,
    workspace: "/tmp",
    images: types.any_images,
    clip_room: types.any_images.clip_budget,
    storage: storage.host(ledger),
  )
}

fn let_owner(host: runtime.Runtime) -> Pid {
  let assert Ok(pid) = process.subject_owner(host.subject)
  pid
}

/// Reconciling a generation whose driver pid already died must fall back to
/// stop_recorded instead of wedging failed_stops forever on "kernel lost
/// before its processes could be supervised".
pub fn reconcile_generation_with_dead_driver_does_not_wedge_failed_stops_test() -> Nil {
  let host = memory_host()
  let workspace = scratch.directory("proc-fx-ws-")
  let assert Ok(prepared) =
    runtime.prepare_session(host, "reconcile-dead", workspace)
  let initial = get_runtime_state(let_owner(host))
  let dead = dead_pid()
  let session =
    runtime_state.Session(
      "reconcile-dead",
      workspace,
      dead,
      runtime.ledger(host),
      prepared.composition,
      prepared.instructions,
      prepared.context,
      runtime_state.Resumed,
    )
  let gen = reference.new()
  let state =
    kernels.reconcile_generation(
      initial,
      "reconcile-dead",
      gen,
      Some(session),
      fn() { Nil },
    )
  let assert [runtime_state.StopKernel(_, stop_gen, run)] = state.waiting
  let outcome = run()
  should.equal(outcome, Ok(Nil))
  let settled =
    kernels.stopped(
      runtime_state.State(..state, waiting: []),
      "reconcile-dead",
      stop_gen,
      outcome,
    )
  should.equal(runtime_state.stop_failure(settled, "reconcile-dead"), None)
  runtime.stop(host)
  scratch.cleanup(workspace)
}

/// A retired kernel whose first stop failed while its driver was alive, and
/// whose driver died before RestartKernel retried, must not keep failing forever
/// with "kernel lost before its processes could be supervised".
pub fn retired_dead_driver_does_not_wedge_restart_retry_test() -> Nil {
  let host = memory_host()
  let initial = get_runtime_state(let_owner(host))
  let driver = process.spawn_unlinked(fn() { process.sleep(60_000) })
  let state =
    kernels.retire(initial, "dead-retire", fn() { python.stop(driver) })
  let assert [runtime_state.StopKernel(_, first_gen, _)] = state.waiting
  // Simulate first stop failure while driver was alive.
  let state =
    kernels.stopped(
      runtime_state.State(..state, waiting: []),
      "dead-retire",
      first_gen,
      Error("kernel: process group 99999 survived SIGTERM+SIGKILL"),
    )
  should.be_true(
    option.is_some(runtime_state.stop_failure(state, "dead-retire")),
  )
  // Now the driver dies before RestartKernel retries.
  process.kill(driver)
  let monitor = process.monitor(driver)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(5000)
  let answered = process.new_subject()
  let state =
    kernels.begin_stop(
      state,
      "dead-retire",
      runtime_state.RestartKernel(process.send(answered, _)),
    )
  let assert [runtime_state.StopKernel(_, retry_gen, run)] = state.waiting
  let outcome = run()
  should.equal(outcome, Ok(Nil))
  let settled =
    kernels.stopped(
      runtime_state.State(..state, waiting: []),
      "dead-retire",
      retry_gen,
      outcome,
    )
  should.equal(runtime_state.stop_failure(settled, "dead-retire"), None)
  should.equal(process.receive(answered, 1000), Ok(Ok(Nil)))
  runtime.stop(host)
}

pub fn kernel_execute_splits_size_and_timeout_errors_property_test() -> Nil {
  let kernel = dead_pid()
  let bad_timeouts =
    qcheck.from_generators(qcheck.bounded_int(-5000, 0), [
      qcheck.bounded_int(3_600_001, 20_000_000),
    ])
  albedo_property.run(60, bad_timeouts, fn(bad_timeout) {
    let assert Error(python.Invalid(message)) =
      python.execute(kernel, "c1", "print(1)", bad_timeout)
    should.be_true(string.contains(message, int.to_string(bad_timeout)))
    should.be_true(string.contains(message, "timeout_ms"))
    should.be_false(string.contains(message, "1 MiB"))
    should.be_false(string.contains(message, "1048576"))
  })

  let oversized = string.repeat("a", 1_048_577)
  let assert Error(python.Invalid(size_msg)) =
    python.execute(kernel, "c2", oversized, 300_000)
  should.be_true(string.contains(size_msg, "1048577"))
  should.be_true(string.contains(size_msg, "1 MiB"))
  should.be_true(string.contains(size_msg, "cells.run"))
  should.be_false(string.contains(size_msg, "timeout"))

  let assert Error(python.Invalid(both_msg)) =
    python.execute(kernel, "c3", oversized, 14_400_000)
  should.be_true(string.contains(both_msg, "1048577"))
  should.be_true(string.contains(both_msg, "14400000"))
  should.be_true(string.contains(both_msg, "cells.run"))
}

pub fn python_tool_timeout_errors_coordinate_and_name_offending_values_test() -> Nil {
  let assert Ok(ledger) =
    store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = cells.initialise(storage.host(ledger))
  let tool = python_tool.tool()

  // Out-of-range integer timeout_ms (e.g. 14400000 = 4h)
  let ctx1 = tool_context(ledger, "sess-to", "call-int")
  let args1 =
    json.object([
      #("code", json.string("x = 1")),
      #("timeout_ms", json.int(14_400_000)),
    ])
    |> json.to_string
  let assert Ok(extension.Output(text: text1, failed: True, ..)) =
    tool.invoke(ctx1, args1)
  let assert Ok(#(id1, err1)) =
    json.parse(text1, {
      use id <- decode.field("cell_id", decode.string)
      use err <- decode.field("error", decode.string)
      decode.success(#(id, err))
    })
  should.be_true(string.contains(err1, "14400000"))
  should.be_true(string.contains(err1, "cells.run('" <> id1 <> "')"))
  should.be_false(string.contains(err1, "1 MiB"))
  let assert Ok(saved1) = cells.get(storage.host(ledger), id1)
  should.equal(saved1.source, "x = 1")

  // Non-integer timeout_ms (string / float)
  let ctx2 = tool_context(ledger, "sess-to", "call-str")
  let args2 =
    json.object([
      #("code", json.string("y = 2")),
      #("timeout_ms", json.string("4h")),
    ])
    |> json.to_string
  let assert Ok(extension.Output(text: text2, failed: True, ..)) =
    tool.invoke(ctx2, args2)
  let assert Ok(#(id2, err2)) =
    json.parse(text2, {
      use id <- decode.field("cell_id", decode.string)
      use err <- decode.field("error", decode.string)
      decode.success(#(id, err))
    })
  should.be_true(string.contains(err2, "4h"))
  should.be_true(string.contains(err2, "must be an integer from 1 to 3600000"))
  should.be_true(string.contains(err2, "cells.run('" <> id2 <> "')"))
  let assert Ok(saved2) = cells.get(storage.host(ledger), id2)
  should.equal(saved2.source, "y = 2")

  store.close(ledger)
}
