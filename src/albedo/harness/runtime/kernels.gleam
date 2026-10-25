//// Kernel plumbing for the runtime actor: opening, resuming, and ending a
//// session's Python kernel, and the routes a kernel's host calls come in on.

import albedo/daemon/store
import albedo/harness/extension
import albedo/harness/extension/composition
import albedo/harness/extensions/python/kernel as python
import albedo/harness/extensions/python/link
import albedo/harness/hook
import albedo/harness/host
import albedo/harness/rpc
import albedo/harness/runtime/state as runtime_state
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process
import gleam/erlang/reference.{type Reference}
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// End the kernel process only: the prepared composition, and any managed
/// resources it holds, stay ready for the next open.
pub fn drop_kernel(context: String, session: runtime_state.Session) -> Nil {
  case python.stop(session.kernel) {
    Ok(_) -> Nil
    Error(report) -> io.println_error(context <> ": " <> report)
  }
}

pub fn close_cached_at(state: runtime_state.State, id: String) -> Nil {
  case dict.get(state.compositions, id) {
    Ok(cached) -> composition.close(cached.composition)
    Error(_) -> Nil
  }
}

pub fn checked_id(id: String) -> Result(String, python.Error) {
  case string.trim(id) == "" || string.byte_size(id) > 256 {
    True ->
      Error(python.Invalid("session id must be nonempty and <= 256 bytes"))
    False -> Ok(id)
  }
}

pub fn kernel_routes(
  owner: store.Store,
  id: String,
  cached: runtime_state.Cached,
) -> fn(String, Dynamic) -> String {
  // Each RPC copies this closure. Capture routes and context, not cached.
  let runtime_state.Cached(cwd: workspace, composition: composed, ..) = cached
  let routes = [
    hook.route(composition.hooks(composed)),
    ..composition.routes(composed)
  ]
  let context =
    host.Context(
      owner,
      id,
      workspace,
      extension.searches(composition.extensions(composed)),
      extension.worktrees(composition.extensions(composed)),
      extension.imagegens(composition.extensions(composed)),
    )
  fn(method, args) { rpc.handle(routes, context, method, args) }
}

/// Boot a kernel over one composition. A failed boot keeps the composition:
/// it is valid, and the next open retries only the kernel.
pub fn open_with_spare(
  owner: store.Store,
  id: String,
  cached: runtime_state.Cached,
  spare: Option(python.Spare),
) -> Result(runtime_state.Session, python.Error) {
  python.open_with_spare(
    owner,
    id,
    cached.cwd,
    kernel_routes(owner, id, cached),
    composition.python_modules(cached.composition),
    spare,
  )
  |> result.map(fn(opened) {
    let origin = case opened.1 {
      python.Attached -> runtime_state.Resumed
      python.Booted(lost_jobs, loss_reason, unreachable, fallback) ->
        runtime_state.Fresh(lost_jobs, loss_reason, unreachable, fallback)
    }
    session_over(owner, id, cached, opened.0, origin)
  })
}

pub fn session_over(
  owner: store.Store,
  id: String,
  cached: runtime_state.Cached,
  kernel: python.Kernel,
  origin: runtime_state.Origin,
) -> runtime_state.Session {
  runtime_state.Session(
    id,
    cached.cwd,
    kernel,
    owner,
    cached.composition,
    cached.instructions,
    cached.context,
    origin,
  )
}

/// A replacement kernel staged beside the session's published one, over
/// `cached`; `link.publish` on the record makes it the session's.
pub fn stage(
  owner: store.Store,
  id: String,
  cached: runtime_state.Cached,
) -> Result(#(python.Kernel, link.Record), python.Error) {
  python.stage(
    owner,
    id,
    cached.cwd,
    kernel_routes(owner, id, cached),
    composition.python_modules(cached.composition),
  )
}

/// Swap a stale kernel for one on the current bundle and modules, carrying
/// its namespace: the session over the new kernel, and what came across.
pub fn upgrade(
  owner: store.Store,
  id: String,
  cached: runtime_state.Cached,
  kernel: python.Kernel,
) -> Result(#(runtime_state.Session, python.Carried), python.UpgradeFailure) {
  python.upgrade(
    owner,
    id,
    cached.cwd,
    kernel_routes(owner, id, cached),
    composition.python_modules(cached.composition),
    kernel,
  )
  |> result.map(fn(upgraded) {
    let #(kernel, carried) = upgraded
    #(
      session_over(owner, id, cached, kernel, runtime_state.Upgraded(carried)),
      carried,
    )
  })
}

/// The session's recorded kernel attached again, or None when it is gone.
pub fn resume_kernel(
  owner: store.Store,
  id: String,
  cached: runtime_state.Cached,
) -> Option(runtime_state.Session) {
  python.resume(
    owner,
    id,
    cached.cwd,
    kernel_routes(owner, id, cached),
    composition.python_modules(cached.composition),
  )
  |> option.map(fn(kernel) {
    session_over(owner, id, cached, kernel, runtime_state.Resumed)
  })
}

/// Reserve the session until its stop and resource cleanup have finished.
pub fn begin_stop(
  state: runtime_state.State,
  id: String,
  action: runtime_state.StopAction,
) -> runtime_state.State {
  let generation = reference.new()
  let current = dict.get(state.sessions, id) |> option.from_result
  let cached = dict.get(state.compositions, id) |> option.from_result
  let owner = state.ledger
  let retry = dict.has_key(state.failed_stops, id)
  let detach =
    state.detaching
    && case action {
      runtime_state.ForgetKernel(_) -> True
      _ -> False
    }
  let close = case action {
    runtime_state.ResetKernel(_)
    | runtime_state.RestartKernel(_)
    | runtime_state.RetireKernel -> False
    _ -> True
  }
  let run = fn() {
    use _ <- result.try(case current {
      Some(session) if detach -> {
        python.detach(session.kernel)
        Ok(Nil)
      }
      Some(session) ->
        case python.alive(session.kernel) {
          True ->
            case python.stop(session.kernel) {
              Ok(_) -> Ok(Nil)
              // The owner can exit during the call (a cell's forced stop ends
              // it); its recorded processes are then supervised directly.
              Error(reason) ->
                case python.alive(session.kernel) {
                  True -> Error(reason)
                  False -> python.stop_recorded(owner, id)
                }
            }
          False -> python.stop_recorded(owner, id)
        }
      None ->
        case action {
          // A restart after a daemon restart may come before the recorded
          // kernel was attached again; it must not come back afterwards.
          runtime_state.DeleteKernel(_) | runtime_state.RestartKernel(_) ->
            python.stop_recorded(owner, id)
          _ if retry -> python.stop_recorded(owner, id)
          _ -> Ok(Nil)
        }
    })
    use _ <- result.try(case action {
      runtime_state.DeleteKernel(_) | runtime_state.RestartKernel(_) ->
        link.forget_lost(owner, id)
      _ -> Ok(Nil)
    })
    case cached, close {
      Some(cached), True -> composition.close(cached.composition)
      _, _ -> Nil
    }
    Ok(Nil)
  }
  enqueue_stop(state, id, generation, action, run)
}

/// Retire an orphaned worker result through the same bounded stop admission.
pub fn retire(
  state: runtime_state.State,
  id: String,
  cleanup: fn() -> Nil,
) -> runtime_state.State {
  enqueue_stop(state, id, reference.new(), runtime_state.RetireKernel, fn() {
    cleanup()
    Ok(Nil)
  })
}

/// Stop whatever the session's kernel became after kernel work ended without
/// reporting: the handle that work was given, if any, then the recorded
/// kernel. `after` runs once the stop has been attempted. An unconfirmed stop
/// fences the session through `failed_stops` until a later stop confirms.
pub fn reconcile(
  state: runtime_state.State,
  id: String,
  known: Option(runtime_state.Session),
  after: fn() -> Nil,
) -> runtime_state.State {
  let owner = state.ledger
  enqueue_stop(state, id, reference.new(), runtime_state.RetireKernel, fn() {
    case known {
      Some(session) -> drop_kernel("kernel work without a result", session)
      None -> Nil
    }
    let stopped = python.stop_recorded(owner, id)
    after()
    stopped
  })
}

fn enqueue_stop(
  state: runtime_state.State,
  id: String,
  generation: Reference,
  action: runtime_state.StopAction,
  run: fn() -> Result(Nil, String),
) -> runtime_state.State {
  runtime_state.State(
    ..state,
    stopping: dict.insert(
      state.stopping,
      id,
      runtime_state.Stopping(generation, action),
    ),
    waiting: list.append(state.waiting, [
      runtime_state.StopKernel(id, generation, run),
    ]),
  )
}

pub fn stopped(
  state: runtime_state.State,
  id: String,
  generation: Reference,
  outcome: Result(Nil, String),
) -> runtime_state.State {
  case dict.get(state.stopping, id) {
    Ok(runtime_state.Stopping(current, action)) if current == generation -> {
      let state =
        runtime_state.State(..state, stopping: dict.delete(state.stopping, id))
      let state = case outcome {
        Error(reason) ->
          runtime_state.State(
            ..state,
            failed_stops: dict.insert(state.failed_stops, id, reason),
          )
        Ok(_) -> {
          let state =
            runtime_state.State(
              ..state,
              failed_stops: dict.delete(state.failed_stops, id),
            )
          let state = case action {
            runtime_state.RetireKernel -> state
            _ -> runtime_state.without_session(state, id)
          }
          case action {
            runtime_state.ResetKernel(_)
            | runtime_state.RestartKernel(_)
            | runtime_state.RetireKernel -> state
            _ ->
              runtime_state.State(
                ..state,
                compositions: dict.delete(state.compositions, id),
                desired: dict.delete(state.desired, id),
              )
          }
        }
      }
      case action {
        runtime_state.RetireKernel ->
          case outcome {
            Error(reason) ->
              io.println_error("kernel cleanup " <> id <> ": " <> reason)
            Ok(_) -> Nil
          }
        runtime_state.DeleteKernel(reply) -> process.send(reply, outcome)
        runtime_state.ResetKernel(reply) | runtime_state.ForgetKernel(reply) -> {
          case outcome {
            Error(reason) ->
              io.println_error("kernel release " <> id <> ": " <> reason)
            Ok(_) -> Nil
          }
          process.send(reply, Nil)
        }
        runtime_state.RestartKernel(answer) -> {
          case outcome {
            Error(reason) ->
              io.println_error("kernel restart " <> id <> ": " <> reason)
            Ok(_) -> Nil
          }
          answer(outcome)
        }
      }
      runtime_state.replay(state, id)
    }
    _ -> state
  }
}
