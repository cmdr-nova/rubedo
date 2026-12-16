//// Requester withdrawal. Execution and resource settlement remain in boot.

import albedo/runtime/admission
import albedo/runtime/state as runtime_state
import gleam/bool
import gleam/dict
import gleam/erlang/process
import gleam/erlang/reference.{type Reference}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

pub fn cancel(
  state: runtime_state.State,
  ticket: admission.Ticket,
) -> runtime_state.State {
  use <- bool.guard(when: list.contains(state.withdrawn, ticket), return: state)
  withdraw(
    runtime_state.State(..state, withdrawn: [ticket, ..state.withdrawn]),
    ticket,
  )
}

pub fn preserves_intent(message: runtime_state.Message) -> Bool {
  case message {
    runtime_state.Reset(..)
    | runtime_state.Restart(..)
    | runtime_state.Forget(..)
    | runtime_state.Delete(..)
    | runtime_state.Upgrade(..)
    | runtime_state.Reattach(..) -> True
    _ -> False
  }
}

fn withdraw(
  state: runtime_state.State,
  ticket: admission.Ticket,
) -> runtime_state.State {
  case dict.get(state.requests, ticket) {
    Ok(message) ->
      case preserves_intent(message) {
        True -> state
        False -> withdraw_cancellable(state, ticket)
      }
    Error(_) -> withdraw_cancellable(state, ticket)
  }
}

fn withdraw_cancellable(
  state: runtime_state.State,
  ticket: admission.Ticket,
) -> runtime_state.State {
  let deferred =
    dict.map_values(state.deferred, fn(_, messages) {
      list.filter(messages, fn(message) {
        case message {
          runtime_state.Submitted(found, _) -> found != ticket
          _ -> True
        }
      })
    })
    |> dict.filter(fn(_, messages) { messages != [] })
  let removed = deferred != state.deferred
  let state = runtime_state.State(..state, deferred: deferred)
  case dict.get(state.requests, ticket) {
    Error(_) -> {
      admission.release(ticket)
      state
    }
    Ok(_) if removed -> {
      admission.release(ticket)
      state
    }
    Ok(message) ->
      case message {
        runtime_state.Open(id, ..)
        | runtime_state.Prepare(id, ..)
        | runtime_state.Peek(id, ..) -> withdraw_waiter(state, id, ticket)
        runtime_state.ObserveComposition(..)
        | runtime_state.ObserveCatalog(..) ->
          withdraw_observation(state, ticket)
        // Once accepted, reload/upgrade and explicit lifecycle actions must
        // finish ownership settlement even after their requester withdraws.
        runtime_state.Reload(..)
        | runtime_state.ReloadDesired(..)
        | runtime_state.Upgrade(..)
        | runtime_state.Reset(..)
        | runtime_state.Restart(..)
        | runtime_state.Forget(..)
        | runtime_state.Delete(..)
        | runtime_state.Reattach(..) -> state
        _ -> {
          admission.release(ticket)
          state
        }
      }
  }
}

fn withdraw_observation(
  state: runtime_state.State,
  ticket: admission.Ticket,
) -> runtime_state.State {
  let active =
    dict.to_list(state.working)
    |> list.find(fn(entry) {
      case entry.1.request {
        Some(runtime_state.Observe(ticket: Some(found), ..)) -> found == ticket
        _ -> False
      }
    })
  let state =
    runtime_state.State(
      ..state,
      waiting: list.filter(state.waiting, fn(request) {
        case request {
          runtime_state.Observe(ticket: Some(found), ..) -> found != ticket
          _ -> True
        }
      }),
    )
  case active {
    Ok(#(worker_ticket, work)) -> {
      // nolint: albedo_process_kill -- Kills unlinked request worker on cancellation.
      process.kill(work.pid)
      runtime_state.State(..state, cancelled: [
        #(ticket, worker_ticket),
        ..state.cancelled
      ])
    }
    Error(_) -> {
      admission.release(ticket)
      state
    }
  }
}

fn withdraw_waiter(
  state: runtime_state.State,
  id: String,
  ticket: admission.Ticket,
) -> runtime_state.State {
  let generation =
    dict.get(state.booting, id)
    |> result.map(fn(booting) { booting.generation })
  let booting = case dict.get(state.booting, id) {
    Ok(booting) ->
      dict.insert(
        state.booting,
        id,
        runtime_state.Booting(
          ..booting,
          waiters: list.filter(booting.waiters, fn(waiter) {
            waiter.ticket != Some(ticket)
          }),
        ),
      )
    Error(_) -> state.booting
  }
  let commands =
    dict.map_values(state.commands, fn(session, waiters) {
      case session == id {
        True ->
          list.filter(waiters, fn(waiter) { waiter.ticket != Some(ticket) })
        False -> waiters
      }
    })
    |> dict.filter(fn(_, waiters) { waiters != [] })
  let state = runtime_state.State(..state, booting: booting, commands: commands)
  case generation {
    Error(_) -> {
      admission.release(ticket)
      state
    }
    Ok(generation) -> withdraw_generation(state, id, ticket, generation)
  }
}

fn withdraw_generation(
  state: runtime_state.State,
  id: String,
  ticket: admission.Ticket,
  generation: Reference,
) -> runtime_state.State {
  let active =
    dict.to_list(state.working)
    |> list.find(fn(entry) {
      case entry.1.request {
        Some(request) -> targets(request, id, generation)
        None -> False
      }
    })
  let empty = case dict.get(state.booting, id) {
    Ok(booting) -> booting.waiters == [] && !dict.has_key(state.commands, id)
    Error(_) -> True
  }
  let disposable = generation_disposable(state, id, generation, active)
  case active {
    Ok(#(worker_ticket, work)) ->
      cancel_active_generation(
        state,
        ticket,
        generation,
        worker_ticket,
        work,
        empty && disposable,
      )
    Error(_) -> {
      admission.release(ticket)
      use <- bool.guard(when: !empty || !disposable, return: state)
      runtime_state.State(
        ..state,
        waiting: list.filter(state.waiting, fn(request) {
          !targets(request, id, generation)
        }),
        booting: dict.delete(state.booting, id),
        preparing: dict.delete(state.preparing, id),
      )
      |> runtime_state.replay(id)
    }
  }
}

fn generation_disposable(
  state: runtime_state.State,
  id: String,
  generation: Reference,
  active: Result(#(Reference, runtime_state.Work), Nil),
) -> Bool {
  case dict.get(state.preparing, id) {
    Ok(runtime_state.Preparation(work: runtime_state.CommandsOrOpen, ..)) ->
      True
    Ok(_) -> False
    Error(_) ->
      has_waiting_boot(state.waiting, id, generation) || is_active_boot(active)
  }
}

fn has_waiting_boot(
  waiting: List(runtime_state.BootRequest),
  id: String,
  generation: Reference,
) -> Bool {
  list.any(waiting, fn(request) {
    case request {
      runtime_state.BootKernel(..) -> targets(request, id, generation)
      _ -> False
    }
  })
}

fn is_active_boot(
  active: Result(#(Reference, runtime_state.Work), Nil),
) -> Bool {
  case active {
    Ok(#(_, work)) ->
      case work.request {
        Some(runtime_state.BootKernel(..)) -> True
        _ -> False
      }
    Error(_) -> False
  }
}

fn cancel_active_generation(
  state: runtime_state.State,
  ticket: admission.Ticket,
  generation: Reference,
  worker_ticket: Reference,
  work: runtime_state.Work,
  discard: Bool,
) -> runtime_state.State {
  case discard, work.request {
    // Once a launch is running, let it report a verified handle.
    // Settlement discards the generation and retires that handle.
    True, Some(runtime_state.BootKernel(..)) -> Nil
    True, _ -> {
      // nolint: albedo_process_kill -- Kills unlinked request worker when generation is discarded.
      process.kill(work.pid)
    }
    False, _ -> Nil
  }
  runtime_state.State(
    ..state,
    cancelled: [#(ticket, worker_ticket), ..state.cancelled],
    discarded: case discard {
      True -> [generation, ..state.discarded]
      False -> state.discarded
    },
  )
}

fn targets(
  request: runtime_state.BootRequest,
  id: String,
  generation: Reference,
) -> Bool {
  case request {
    runtime_state.Compose(id: found, generation: current, ..)
    | runtime_state.BootKernel(found, current, ..)
    | runtime_state.AttachKernel(found, current, ..)
    | runtime_state.UpgradeKernel(found, current, ..)
    | runtime_state.RecomposeDesired(found, current, ..)
    | runtime_state.SwapStale(found, current, ..)
    | runtime_state.ApplyReload(found, current, ..) ->
      found == id && current == generation
    _ -> False
  }
}

/// Worker death and result delivery both reach this after winning its ticket.
pub fn settled(
  state: runtime_state.State,
  worker: Reference,
  request: Option(runtime_state.BootRequest),
) -> runtime_state.State {
  let #(ended, remaining) =
    list.partition(state.cancelled, fn(entry) { entry.1 == worker })
  list.each(ended, fn(entry) { admission.release(entry.0) })
  let state = runtime_state.State(..state, cancelled: remaining)
  let generation = case request {
    Some(runtime_state.Compose(id: id, generation: generation, ..))
    | Some(runtime_state.BootKernel(id, generation, ..)) ->
      Some(#(id, generation))
    _ -> None
  }
  case generation {
    Some(#(id, generation)) ->
      case list.contains(state.discarded, generation) {
        False -> state
        True ->
          runtime_state.State(
            ..state,
            booting: dict.delete(state.booting, id),
            preparing: dict.delete(state.preparing, id),
            discarded: list.filter(state.discarded, fn(found) {
              found != generation
            }),
          )
          |> runtime_state.replay(id)
      }
    None -> state
  }
}

/// Retry observations retain their original requester reservation.
pub fn observation_ticket(
  state: runtime_state.State,
  reply: runtime_state.ObservationReply,
) -> Option(admission.Ticket) {
  dict.to_list(state.requests)
  |> list.find_map(fn(entry) {
    case entry.1, reply {
      runtime_state.ObserveComposition(_, _, wanted),
        runtime_state.CompositionReply(found)
        if wanted == found
      -> Ok(entry.0)
      runtime_state.ObserveCatalog(_, _, wanted),
        runtime_state.CatalogReply(found)
        if wanted == found
      -> Ok(entry.0)
      _, _ -> Error(Nil)
    }
  })
  |> option.from_result
}
