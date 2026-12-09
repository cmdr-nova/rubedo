//// A worker that removes the `creds.json` secrets no row selects. An
//// extension that saves secrets with `credentials.replace` loses rows without
//// running its own cleanup: a session deletion cascades them in SQLite, and a
//// crash can stop a create, rotation, or delete between its two writes. The
//// worker sweeps once at startup and then every `interval_ms`, so what those
//// leave behind is removed within that interval.

import albedo_clock
import albedo_process
import albedo_protect
import albedo_sdk/log
import albedo_sdk/storage
import albedo_sdk/supervisor_owner
import gleam/erlang/process.{type Subject}
import gleam/otp/actor
import gleam/otp/static_supervisor as supervisor
import gleam/otp/supervision
import gleam/result

/// How often the worker sweeps after its first sweep.
pub const interval_ms = 60_000

/// Starts a supervised worker that runs `sweep` now and every `interval_ms`.
/// The store behind `db` owns it, so it stops before the store closes. A
/// failed sweep is logged under `label` and tried again at the next interval.
pub fn start(
  db: storage.Storage,
  label: String,
  sweep: fn() -> Result(Nil, String),
) -> Result(Nil, String) {
  supervisor_owner.start(
    storage.owner(db),
    fn() {
      supervisor.new(supervisor.OneForOne)
      |> supervisor.restart_tolerance(intensity: 10, period: 60)
      |> supervisor.add(supervision.worker(fn() { worker(label, sweep) }))
      |> supervisor.start
      |> result.map(fn(started) { started.pid })
      |> result.map_error(fn(reason) {
        label
        <> " secret sweeper failed: "
        <> albedo_process.describe_start_error(reason)
      })
    },
    fn(stop) { storage.stop_before_close(db, stop) },
  )
}

type Message {
  Sweep
}

fn worker(
  label: String,
  sweep: fn() -> Result(Nil, String),
) -> Result(actor.Started(Subject(Message)), actor.StartError) {
  actor.new_with_initialiser(5000, fn(self) {
    process.send(self, Sweep)
    Ok(actor.initialised(self) |> actor.returning(self))
  })
  |> actor.on_message(fn(self, _message) {
    case albedo_protect.attempt(sweep) {
      Ok(Ok(Nil)) -> Nil
      Ok(Error(reason)) ->
        log.warning(label <> ": secret sweep failed: " <> reason)
      Error(crash) -> log.error(label <> ": secret sweep crashed: " <> crash)
    }
    albedo_clock.send_after(self, interval_ms, Sweep)
    actor.continue(self)
  })
  |> actor.start
}
