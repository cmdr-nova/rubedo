//// The runtime's scheduler: admits waiting preparations, boots, attaches,
//// upgrades, and observations into a bounded set of workers, and reattaches
//// recorded kernels after a daemon restart.

import albedo/clock
import albedo/daemon/store
import albedo/harness/extension/composition
import albedo/harness/extensions/python/kernel as python
import albedo/harness/protect
import albedo/harness/runtime/kernels
import albedo/harness/runtime/observation
import albedo/harness/runtime/preparation
import albedo/harness/runtime/reload
import albedo/harness/runtime/state as runtime_state
import albedo/harness/runtime/upgrade
import gleam/dict
import gleam/erlang/process.{type Subject}
import gleam/erlang/reference.{type Reference}
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// Admit the oldest eligible request, preserving order within each class.
/// Kernels belong to the store and outlive the workers that prepare them.
pub fn boot_next(state: runtime_state.State) -> runtime_state.State {
  schedule(refill(discard_stale_spares(state)))
}

fn schedule(state: runtime_state.State) -> runtime_state.State {
  let running = runtime_state.active(state)
  let preparations = running - state.observing
  let queued_stops =
    list.count(state.waiting, fn(request) {
      case request {
        runtime_state.StopKernel(..) -> True
        _ -> False
      }
    })
  let stops = dict.size(state.stopping) - queued_stops
  let #(skipped, eligible) = {
    list.split_while(state.waiting, fn(request) {
      case request {
        runtime_state.StopKernel(..) -> stops >= 2
        runtime_state.WarmSpare(..) -> running >= runtime_state.boot_slots - 1
        // Observing while the session's composition is prepared repeats its
        // discovery and comes back stale; once prepared it reads the cache.
        runtime_state.Observe(id:, ..) ->
          running >= runtime_state.boot_slots
          || state.observing >= runtime_state.boot_slots - 1
          || dict.has_key(state.preparing, id)
        _ ->
          running >= runtime_state.boot_slots
          || preparations >= runtime_state.boot_slots - 1
      }
    })
  }
  case eligible {
    [request, ..rest] -> {
      let state =
        runtime_state.State(
          ..state,
          waiting: list.append(skipped, rest),
          observing: state.observing
            + case request {
              runtime_state.Observe(..) -> 1
              _ -> 0
            },
        )
      let #(state, spare) = reserve_spare(state, request)
      start(state, request, spare)
      schedule(state)
    }
    [] -> state
  }
}

/// Runs `compute` off the actor and sends the actor the message `deliver`
/// makes of its value, or hands the value to `orphaned` when the runtime
/// stopped meanwhile.
fn work(
  self: Subject(runtime_state.Message),
  compute: fn() -> a,
  deliver: fn(a) -> runtime_state.Message,
  orphaned: fn(a) -> Nil,
) -> Nil {
  process.spawn_unlinked(fn() {
    let value = compute()
    case runtime_state.owner_alive(self) {
      True -> process.send(self, deliver(value))
      False -> orphaned(value)
    }
  })
  Nil
}

/// One admitted request's worker. Each captures what it needs from the
/// state here; none holds the state itself.
fn start(
  state: runtime_state.State,
  request: runtime_state.BootRequest,
  spare: Option(python.Spare),
) -> Nil {
  let self = state.self
  let assert Ok(runtime_owner) = process.subject_owner(self)
  let owner = state.ledger
  let inventory = observation.composition_inventory(state)
  case request {
    runtime_state.WarmSpare(ticket) ->
      work(
        self,
        fn() {
          protect.attempt(fn() { python.start_spare(runtime_owner) })
          |> result.replace_error(python.Unavailable("spare worker exited"))
          |> result.flatten
        },
        runtime_state.SpareReady(ticket, _),
        fn(outcome) {
          case outcome {
            Ok(spare) -> {
              let _ = python.stop_spare(spare)
              Nil
            }
            Error(_) -> Nil
          }
        },
      )
    runtime_state.StopSpare(ticket, spare) ->
      work(
        self,
        fn() { python.stop_spare(spare) },
        runtime_state.SpareStopped(ticket, spare, _),
        fn(_) { Nil },
      )
    runtime_state.StopKernel(id, generation, run) ->
      stop_work(self, run, runtime_state.Stopped(id, generation, _))
    runtime_state.Observe(id, home, reply, retries) -> {
      let retained = observation.bases_for(state, id)
      let cached = dict.get(state.compositions, id) |> option.from_result
      work(
        self,
        fn() {
          observation.observe(inventory, retained, cached, home, id, reply)
        },
        fn(read) {
          runtime_state.Observed(
            id,
            home,
            retries,
            cached,
            read.0,
            reply,
            read.1,
          )
        },
        fn(_) { Nil },
      )
    }
    runtime_state.Compose(id, cwd, generation) -> {
      let retained = observation.retained_basis(state)
      work(
        self,
        fn() {
          protect.guarded(fn() {
            preparation.build_cached(inventory, id, cwd, None, [], retained)
          })
        },
        runtime_state.Composed(id, generation, _),
        fn(prepared) {
          case prepared {
            Ok(cached) -> composition.close(cached.composition)
            Error(_) -> Nil
          }
        },
      )
    }
    runtime_state.BootKernel(id, generation, cached) ->
      work(
        self,
        fn() {
          case
            protect.attempt(fn() {
              kernels.open_with_spare(owner, id, cached, spare)
            })
          {
            Ok(result) -> result
            Error(crash) ->
              Error(python.Unavailable("kernel boot failed: " <> crash))
          }
        },
        runtime_state.Booted(id, generation, _),
        drop_if_booted("boot for a stopped runtime"),
      )
    runtime_state.SwapStale(id, generation, cached, session) ->
      work(
        self,
        fn() { upgrade.swap_stale(owner, id, cached, session) },
        runtime_state.Booted(id, generation, _),
        drop_if_booted("upgrade for a stopped runtime"),
      )
    runtime_state.AttachKernel(id, generation, cached, reply) ->
      work(
        self,
        fn() {
          protect.attempt(fn() { kernels.resume_kernel(owner, id, cached) })
          |> result.map_error(fn(crash) {
            python.Unavailable("kernel reattach failed: " <> crash)
          })
        },
        runtime_state.Reattached(id, generation, cached, _, reply),
        fn(outcome) {
          case outcome {
            Ok(Some(session)) ->
              kernels.drop_kernel("reattach for a stopped runtime", session)
            _ -> Nil
          }
          process.send(reply, Nil)
        },
      )
    runtime_state.UpgradeKernel(id, generation, cached, previous, answer) ->
      work(
        self,
        fn() {
          protect.guarded(fn() {
            upgrade.upgrade_value(owner, id, cached, previous)
          })
        },
        runtime_state.UpgradedKernel(id, generation, previous, _, answer),
        fn(outcome) {
          upgrade.discard_upgrade(previous, outcome)
          answer(Error("runtime owner stopped during kernel upgrade"))
        },
      )
    runtime_state.RecomposeDesired(
      id,
      generation,
      cwd,
      previous,
      active_strategy,
      reply,
    ) -> {
      let retained = observation.retained_basis(state)
      work(
        self,
        fn() {
          protect.guarded(fn() {
            reload.recompose_desired(
              inventory,
              retained,
              id,
              cwd,
              previous,
              active_strategy,
            )
          })
          |> result.map_error(fn(reason) {
            "could not reload extensions: " <> reason
          })
        },
        runtime_state.Reloaded(id, generation, previous, _, reply),
        reload.orphaned(previous, _, reply),
      )
    }
  }
}

/// A kernel that booted for a runtime that stopped has no one to hold it.
fn drop_if_booted(
  context: String,
) -> fn(Result(runtime_state.Session, python.Error)) -> Nil {
  fn(outcome) {
    case outcome {
      Ok(session) -> kernels.drop_kernel(context, session)
      Error(_) -> Nil
    }
  }
}

/// Start attaching to a session's recorded kernel, unless the session already
/// has its kernel or is getting one. It takes a boot slot while it runs.
pub fn reattach(
  state: runtime_state.State,
  id: String,
  cwd: String,
  reply: Subject(Nil),
) -> runtime_state.State {
  case dict.has_key(state.preparing, id) {
    True ->
      runtime_state.defer(state, id, runtime_state.Reattach(id, cwd, reply))
    False -> reattach_prepared(state, id, cwd, reply)
  }
}

fn reattach_prepared(
  state: runtime_state.State,
  id: String,
  cwd: String,
  reply: Subject(Nil),
) -> runtime_state.State {
  let busy =
    dict.has_key(state.sessions, id)
    || dict.has_key(state.booting, id)
    || state.detaching
  case busy {
    True -> {
      process.send(reply, Nil)
      state
    }
    False -> {
      let generation = reference.new()
      let state = runtime_state.admit(state, id, generation, [])
      case dict.get(state.compositions, id) {
        Ok(cached) if cached.cwd == cwd ->
          runtime_state.State(
            ..state,
            waiting: list.append(state.waiting, [
              runtime_state.AttachKernel(id, generation, cached, reply),
            ]),
          )
        _ ->
          preparation.prepare(
            state,
            id,
            cwd,
            generation,
            runtime_state.AttachRecorded(reply),
          )
      }
    }
  }
}

/// An attach finished. Whoever asked for the kernel meanwhile gets it; when
/// there was nothing to attach to, they get a fresh boot instead.
pub fn reattached(
  state: runtime_state.State,
  id: String,
  generation: Reference,
  cached: runtime_state.Cached,
  outcome: Result(Option(runtime_state.Session), python.Error),
  reply: Subject(Nil),
) -> runtime_state.State {
  let state = case runtime_state.current_waiters(state, id, generation) {
    Ok(waiters) ->
      preparation.finish_commands(state, id, Ok(cached))
      |> preparation.settled(
        id,
        generation,
        cached,
        option.from_result(outcome) |> option.flatten,
        waiters,
      )
    _ ->
      case outcome {
        Ok(Some(session)) ->
          kernels.retire(state, id, fn() {
            kernels.drop_kernel("reattach for a forgotten session", session)
          })
        _ -> state
      }
  }
  // Answered once the attach is in the state, so a caller's next read sees it.
  process.send(reply, Nil)
  state
}

/// Monitor the blocking worker so an abnormal exit also releases admission.
fn stop_work(
  self: Subject(runtime_state.Message),
  run: fn() -> Result(Nil, String),
  deliver: fn(Result(Nil, String)) -> runtime_state.Message,
) -> Nil {
  process.spawn_unlinked(fn() {
    let reply = process.new_subject()
    let worker =
      process.spawn_unlinked(fn() { process.send(reply, protect.guarded(run)) })
    let monitor = process.monitor(worker)
    let outcome =
      process.new_selector()
      |> process.select(reply)
      |> process.select_specific_monitor(monitor, fn(_) {
        Error("kernel stop worker exited before confirming completion")
      })
      |> process.selector_receive_forever
    process.demonitor_process(monitor)
    process.send(self, deliver(outcome))
  })
  Nil
}

/// Drain resources only after all admitted work, including stops, has settled.
pub fn shutdown(state: runtime_state.State, reply: Subject(Nil)) -> Nil {
  let sessions = dict.values(state.sessions)
  let compositions = dict.values(state.compositions)
  let detach = state.detaching
  let spares = list.append(state.spares, state.retired_spares)
  let ledger = state.ledger
  stop_work(
    state.self,
    fn() {
      list.each(spares, fn(spare) {
        case python.stop_spare(spare) {
          Error(reason) -> io.println_error("spare shutdown: " <> reason)
          Ok(_) -> Nil
        }
      })
      list.each(sessions, fn(session) {
        case detach {
          True -> python.detach(session.kernel)
          False -> kernels.drop_kernel("runtime stop", session)
        }
      })
      list.each(compositions, fn(cached) {
        composition.close(cached.composition)
      })
      store.close(ledger)
      Ok(Nil)
    },
    runtime_state.ShutdownComplete(reply, _),
  )
}

/// Reserve a ready spare before the worker starts. A ticket is never returned.
fn reserve_spare(
  state: runtime_state.State,
  request: runtime_state.BootRequest,
) -> #(runtime_state.State, Option(python.Spare)) {
  case request, state.spares {
    runtime_state.BootKernel(..), [spare, ..rest] -> #(
      runtime_state.State(..state, spares: rest),
      Some(spare),
    )
    _, _ -> #(state, None)
  }
}

/// Refill behind ordinary work and retain a finite ticket for every warmup.
fn refill(state: runtime_state.State) -> runtime_state.State {
  let #(background, foreground) =
    list.partition(state.waiting, fn(request) {
      case request {
        runtime_state.WarmSpare(_) -> True
        _ -> False
      }
    })
  let state =
    runtime_state.State(..state, waiting: list.append(foreground, background))
  let missing =
    wanted_spares(state)
    - list.length(state.spares)
    - dict.size(state.warming)
    - list.length(state.retired_spares)
  case
    missing > 0
    && state.shutdown == None
    && !state.detaching
    && !state.spare_retry
  {
    False -> state
    True -> {
      let ticket = reference.new()
      runtime_state.State(
        ..state,
        warming: dict.insert(state.warming, ticket, False),
        waiting: list.append(state.waiting, [runtime_state.WarmSpare(ticket)]),
      )
      |> refill
    }
  }
}

pub fn spare_ready(
  state: runtime_state.State,
  ticket: Reference,
  outcome: Result(python.Spare, python.Error),
) -> runtime_state.State {
  let valid = dict.get(state.warming, ticket) == Ok(False)
  let state =
    runtime_state.State(..state, warming: dict.delete(state.warming, ticket))
  case outcome {
    Ok(spare) if valid ->
      runtime_state.State(..state, spares: [spare, ..state.spares])
    Ok(spare) -> retire_spares(state, state.spares, [spare])
    Error(_) -> {
      let _ = clock.send_after(state.self, 1000, runtime_state.FillSpares)
      runtime_state.State(..state, spare_retry: True)
    }
  }
}

pub fn invalidate_spares(state: runtime_state.State) -> runtime_state.State {
  let state =
    runtime_state.State(
      ..state,
      warming: dict.map_values(state.warming, fn(_, _) { True }),
    )
  retire_spares(state, [], state.spares)
}

fn discard_stale_spares(state: runtime_state.State) -> runtime_state.State {
  let #(current, stale) = list.partition(state.spares, python.spare_current)
  retire_spares(state, current, stale)
}

fn retire_spares(
  state: runtime_state.State,
  current: List(python.Spare),
  stale: List(python.Spare),
) -> runtime_state.State {
  list.fold(
    stale,
    runtime_state.State(..state, spares: current),
    fn(state, spare) {
      let ticket = reference.new()
      runtime_state.State(
        ..state,
        warming: dict.insert(state.warming, ticket, True),
        waiting: list.append(state.waiting, [
          runtime_state.StopSpare(ticket, spare),
        ]),
      )
    },
  )
}

/// Kernels should be released now: live ones are near the memory budget (as
/// the last sweep measured, or as this many kernels at its average come to)
/// and the runtime is not shutting down or detaching. Release does not wait
/// for a ready spare, so a drained pool costs the next open a cold boot.
pub fn pressed(state: runtime_state.State) -> Bool {
  kernel_pressure(dict.size(state.sessions))
  && state.shutdown == None
  && !state.detaching
}

@external(erlang, "albedo_daemon", "kernel_pressure")
fn kernel_pressure(live: Int) -> Bool

/// How long spares stay warm after the last wake.
const spare_quiet_ms = 60_000

/// Spares are kept only while released sessions wake, since their opens are
/// what adopt one; at rest there are none.
fn wanted_spares(state: runtime_state.State) -> Int {
  case clock.monotonic_ms() < state.spare_demand {
    True -> state.spare_target
    False -> 0
  }
}

/// A released session woke: keep spares warm until `spare_quiet_ms` passes
/// without another.
pub fn want_spares(state: runtime_state.State) -> runtime_state.State {
  let _ =
    clock.send_after(state.self, spare_quiet_ms, runtime_state.SparesQuiet)
  // Scaled like the timer, which checks it.
  runtime_state.State(
    ..state,
    spare_demand: clock.monotonic_ms() + clock.delay_ms(spare_quiet_ms),
  )
}

/// Past the demand, ready spares exit.
pub fn spares_quiet(state: runtime_state.State) -> runtime_state.State {
  case wanted_spares(state) {
    0 -> retire_spares(state, [], state.spares)
    _ -> state
  }
}
