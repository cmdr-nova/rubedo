//// The runtime's scheduler: admits waiting preparations, boots, attaches,
//// upgrades, and observations into a bounded set of workers, and reattaches
//// recorded kernels after a daemon restart.

import albedo/clock
import albedo/daemon/store
import albedo/harness/extension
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
      schedule(start(state, request, spare))
    }
    [] -> state
  }
}

/// Runs `compute` off the actor as admitted work under a fresh ticket. The
/// worker reports `deliver(value)`, then stays until the runtime settles that
/// result; if the runtime ends first, `orphaned` releases the value. When the
/// worker exits without reporting, the runtime handles `abandoned` instead.
fn work(
  state: runtime_state.State,
  compute: fn() -> a,
  report: Report(a),
) -> runtime_state.State {
  let self = state.self
  let ticket = reference.new()
  let assert Ok(runtime) = process.subject_owner(self)
  let pid =
    process.spawn_unlinked(fn() {
      let value = compute()
      let settled = process.new_subject()
      let runtime_exit = process.monitor(runtime)
      process.send(
        self,
        runtime_state.Finished(ticket, report.deliver(value), settled),
      )
      let accepted =
        process.new_selector()
        |> process.select_map(settled, fn(_) { True })
        |> process.select_specific_monitor(runtime_exit, fn(_) { False })
        |> process.selector_receive_forever
      case accepted {
        True -> Nil
        False -> report.orphaned(value)
      }
    })
  let monitor = process.monitor(pid)
  runtime_state.State(
    ..state,
    working: dict.insert(
      state.working,
      ticket,
      runtime_state.Work(pid, monitor, report.abandoned),
    ),
  )
}

/// How one kind of admitted work reports: its result message, how a value
/// nobody settles is released, and what stands in for a missing result.
type Report(a) {
  Report(
    deliver: fn(a) -> runtime_state.Message,
    orphaned: fn(a) -> Nil,
    abandoned: runtime_state.Message,
  )
}

fn ignored(_value: a) -> Nil {
  Nil
}

/// A tracked worker's result arrived: retire its ticket. `Error` means the
/// ticket was already settled, so the result is a duplicate to ignore.
pub fn finish(
  state: runtime_state.State,
  ticket: Reference,
) -> Result(runtime_state.State, Nil) {
  use work <- result.map(dict.get(state.working, ticket))
  process.demonitor_process(work.monitor)
  runtime_state.State(..state, working: dict.delete(state.working, ticket))
}

/// A monitored process ended. For admitted work that never reported, the
/// message standing in for its result; anything else is not ours to settle.
pub fn exited(
  state: runtime_state.State,
  down: process.Down,
) -> Result(#(runtime_state.State, runtime_state.Message), Nil) {
  let found = case down {
    process.ProcessDown(monitor:, ..) ->
      dict.to_list(state.working)
      |> list.find(fn(entry) { { entry.1 }.monitor == monitor })
    process.PortDown(..) -> Error(Nil)
  }
  use #(ticket, work) <- result.map(found)
  #(
    runtime_state.State(..state, working: dict.delete(state.working, ticket)),
    work.abandoned,
  )
}

/// One admitted request's worker. Each captures what it needs from the
/// state here; none holds the state itself.
fn start(
  state: runtime_state.State,
  request: runtime_state.BootRequest,
  spare: Option(python.Spare),
) -> runtime_state.State {
  let assert Ok(runtime_owner) = process.subject_owner(state.self)
  let owner = state.ledger
  let inventory = observation.composition_inventory(state)
  let lost = fn(kind) {
    runtime_state.Abandoned(request, kind <> " worker exited before reporting")
  }
  case request {
    runtime_state.WarmSpare(ticket) ->
      work(
        state,
        fn() {
          protect.attempt(fn() { python.start_spare(runtime_owner) })
          |> result.replace_error(python.Unavailable("spare worker exited"))
          |> result.flatten
        },
        Report(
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
          runtime_state.SpareAbandoned(ticket),
        ),
      )
    runtime_state.StopSpare(ticket, spare) ->
      work(
        state,
        fn() { python.stop_spare(spare) },
        Report(
          runtime_state.SpareStopped(ticket, spare, _),
          ignored,
          runtime_state.SpareStopped(
            ticket,
            spare,
            Error("spare stop worker exited before reporting"),
          ),
        ),
      )
    runtime_state.StopKernel(id, generation, run) ->
      work(
        state,
        fn() { protect.guarded(run) },
        Report(
          runtime_state.Stopped(id, generation, _),
          ignored,
          runtime_state.Stopped(
            id,
            generation,
            Error("kernel stop worker exited before confirming completion"),
          ),
        ),
      )
    runtime_state.Observe(id, home, reply, retries) -> {
      let retained = observation.bases_for(state, id)
      let cached = dict.get(state.compositions, id) |> option.from_result
      let reason = "composition observation worker exited before reporting"
      work(
        state,
        fn() {
          observation.observe(inventory, retained, cached, home, id, reply)
        },
        Report(
          fn(
            read: #(
              Result(runtime_state.Desired, String),
              runtime_state.ObservationResult,
            ),
          ) {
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
          ignored,
          runtime_state.Observed(
            id,
            home,
            retries,
            cached,
            Error(reason),
            reply,
            case reply {
              runtime_state.CompositionReply(_) ->
                runtime_state.CompositionResult(Error(reason))
              runtime_state.CatalogReply(_) ->
                runtime_state.CatalogResult(Error(reason))
            },
          ),
        ),
      )
    }
    runtime_state.Compose(id, cwd, generation) -> {
      let retained = observation.retained_basis(state)
      work(
        state,
        fn() {
          let preparation = extension.preparation_owner(runtime_owner)
          protect.guarded(fn() {
            preparation.build_cached(
              inventory,
              preparation,
              id,
              cwd,
              None,
              [],
              retained,
            )
          })
        },
        Report(
          runtime_state.Composed(id, generation, _),
          fn(prepared) {
            case prepared {
              Ok(cached) -> composition.close(cached.composition)
              Error(_) -> Nil
            }
          },
          runtime_state.Composed(
            id,
            generation,
            Error("composition worker exited before reporting"),
          ),
        ),
      )
    }
    runtime_state.BootKernel(id, generation, cached) ->
      work(
        state,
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
        Report(
          runtime_state.Booted(id, generation, _),
          drop_if_booted("boot for a stopped runtime"),
          lost("kernel boot"),
        ),
      )
    runtime_state.SwapStale(id, generation, cached, session) ->
      work(
        state,
        fn() { upgrade.swap_stale(owner, id, cached, session) },
        Report(
          runtime_state.Booted(id, generation, _),
          drop_if_booted("upgrade for a stopped runtime"),
          lost("stale kernel swap"),
        ),
      )
    runtime_state.AttachKernel(id, generation, cached, reply) ->
      work(
        state,
        fn() {
          protect.attempt(fn() { kernels.resume_kernel(owner, id, cached) })
          |> result.map_error(fn(crash) {
            python.Unavailable("kernel reattach failed: " <> crash)
          })
        },
        Report(
          runtime_state.Reattached(id, generation, cached, _, reply),
          fn(outcome) {
            case outcome {
              Ok(Some(session)) ->
                kernels.drop_kernel("reattach for a stopped runtime", session)
              _ -> Nil
            }
            process.send(reply, Nil)
          },
          lost("kernel reattach"),
        ),
      )
    runtime_state.UpgradeKernel(id, generation, cached, previous, answer) ->
      work(
        state,
        fn() {
          protect.guarded(fn() {
            upgrade.upgrade_value(owner, id, cached, previous)
          })
        },
        Report(
          runtime_state.UpgradedKernel(id, generation, previous, _, answer),
          fn(outcome) {
            upgrade.discard_upgrade(previous, outcome)
            answer(Error("runtime owner stopped during kernel upgrade"))
          },
          lost("kernel upgrade"),
        ),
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
        state,
        fn() {
          let preparation = extension.preparation_owner(runtime_owner)
          protect.guarded(fn() {
            reload.recompose_desired(
              inventory,
              preparation,
              retained,
              id,
              cwd,
              active_strategy,
            )
          })
          |> result.map_error(fn(reason) {
            "could not reload extensions: " <> reason
          })
        },
        Report(
          runtime_state.Recomposed(id, generation, previous, _, reply),
          reload.orphaned_candidate(previous, _, reply),
          runtime_state.Recomposed(
            id,
            generation,
            previous,
            Error("could not reload extensions: its preparation exited"),
            reply,
          ),
        ),
      )
    }
    runtime_state.ApplyReload(id, generation, candidate, previous, reply) ->
      work(
        state,
        fn() { reload.apply(inventory, id, candidate, previous) },
        Report(
          runtime_state.Rebound(id, generation, candidate, previous, _, reply),
          reload.orphaned_application(previous, candidate, _, reply),
          lost("reload application"),
        ),
      )
  }
}

/// Kernel work ended without a result, so its effect on the kernel is
/// unknown. Everyone waiting hears so, the still-valid composition stays,
/// and the kernel is stopped to reconcile rather than retried or restored.
pub fn abandoned(
  state: runtime_state.State,
  request: runtime_state.BootRequest,
  reason: String,
) -> runtime_state.State {
  case request {
    runtime_state.BootKernel(id, generation, _) ->
      kernel_lost(state, id, generation, None, reason)
    runtime_state.SwapStale(id, generation, _, session) ->
      kernel_lost(state, id, generation, Some(session), reason)
    runtime_state.AttachKernel(id, generation, _, reply) -> {
      let state = kernel_lost(state, id, generation, None, reason)
      process.send(reply, Nil)
      state
    }
    runtime_state.UpgradeKernel(id, generation, _, previous, answer) -> {
      answer(Error(reason))
      kernel_lost(state, id, generation, previous, reason)
    }
    runtime_state.ApplyReload(id, generation, candidate, previous, reply) ->
      reload.application_abandoned(
        state,
        id,
        generation,
        candidate,
        previous,
        reply,
        reason,
      )
    runtime_state.WarmSpare(..)
    | runtime_state.StopSpare(..)
    | runtime_state.StopKernel(..)
    | runtime_state.Observe(..)
    | runtime_state.Compose(..)
    | runtime_state.RecomposeDesired(..) -> state
  }
}

fn kernel_lost(
  state: runtime_state.State,
  id: String,
  generation: Reference,
  known: Option(runtime_state.Session),
  reason: String,
) -> runtime_state.State {
  case runtime_state.current_waiters(state, id, generation) {
    Error(_) -> kernels.reconcile(state, id, known, fn() { Nil })
    Ok(waiters) -> {
      let state =
        runtime_state.State(..state, booting: dict.delete(state.booting, id))
        |> preparation.finish_commands(
          id,
          dict.get(state.compositions, id) |> result.replace_error(reason),
        )
      list.each(list.reverse(waiters), fn(answer) {
        answer(Error(python.Unavailable(reason)))
      })
      kernels.reconcile(state, id, known, fn() { Nil })
      |> runtime_state.replay(id)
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

/// Drain resources only after all admitted work, including stops, has settled.
pub fn shutdown(
  state: runtime_state.State,
  reply: Subject(Nil),
) -> runtime_state.State {
  let sessions = dict.values(state.sessions)
  let compositions = dict.values(state.compositions)
  let detach = state.detaching
  let spares = list.append(state.spares, state.retired_spares)
  let ledger = state.ledger
  work(
    state,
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
    Report(
      runtime_state.ShutdownComplete(reply, _),
      ignored,
      runtime_state.ShutdownComplete(
        reply,
        Error("runtime shutdown worker exited before confirming cleanup"),
      ),
    ),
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
    - state.unconfirmed_spares
  case
    missing > 0
    && state.shutdown == None
    && !state.detaching
    && !state.spare_retry
    && state.unconfirmed_spares == 0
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

/// The worker may already have allocated a custodian. Release admission,
/// retain its pool budget, and fence new warmups until the runtime ends.
pub fn spare_abandoned(
  state: runtime_state.State,
  ticket: Reference,
) -> runtime_state.State {
  case dict.has_key(state.warming, ticket) {
    False -> state
    True -> {
      io.println_error(
        "spare warmup outcome is unknown; further warmups disabled until runtime restart",
      )
      runtime_state.State(
        ..state,
        warming: dict.delete(state.warming, ticket),
        unconfirmed_spares: state.unconfirmed_spares + 1,
      )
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
