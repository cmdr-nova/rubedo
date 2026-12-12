//// The requests an MCP client asked a server to report progress on
//// (2026-07-28 basic/patterns/progress), kept apart from `client`, which owns
//// their timers. Each notification that moves a request forward goes to its
//// `report` and restarts its wait, which never runs past its ceiling.

import albedo_clock
import albedo_ext_mcp/jsonrpc.{type Incoming}
import albedo_ext_mcp/progress
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process
import gleam/option.{type Option, None, Some}
import gleam/result

/// What a request asking for progress carries: the longest it may wait in
/// all, and where each progress the client accepts goes.
pub type Reporting {
  Reporting(ceiling: Int, report: fn(progress.Progress) -> Nil)
}

/// One request's `idle` wait (ms), while `ceiling_timer` ends it at
/// `ceiling` however much progress comes. `due` is when the current wait
/// ends, and `last` the progress accepted last. `ceiling` and `due` are
/// monotonic milliseconds.
type Watched {
  Watched(
    idle: Int,
    ceiling: Int,
    ceiling_timer: process.Timer,
    due: Int,
    last: Option(Float),
    report: fn(progress.Progress) -> Nil,
  )
}

/// A client's pending requests that asked for progress, by id.
pub opaque type Watches {
  Watches(watched: Dict(Int, Watched))
}

pub fn new() -> Watches {
  Watches(dict.new())
}

/// `watches` with request `id`, sent at `now` with a `timeout` wait, added
/// when it asks for progress, its ceiling's timer started by `start`, which
/// takes the delay in ms.
pub fn watch(
  watches: Watches,
  id: Int,
  timeout: Int,
  reporting: Option(Reporting),
  now: Int,
  start: fn(Int) -> process.Timer,
) -> Watches {
  case reporting {
    None -> watches
    Some(Reporting(ceiling, report)) -> {
      let watched =
        Watched(
          idle: timeout,
          ceiling: now + albedo_clock.delay_ms(ceiling),
          ceiling_timer: start(ceiling),
          due: now + albedo_clock.delay_ms(timeout),
          last: None,
          report:,
        )
      Watches(dict.insert(watches.watched, id, watched))
    }
  }
}

/// `watches` without request `id`, its ceiling's timer stopped.
pub fn forget(watches: Watches, id: Int) -> Watches {
  case dict.get(watches.watched, id) {
    Ok(watched) -> {
      process.cancel_timer(watched.ceiling_timer)
      Watches(dict.delete(watches.watched, id))
    }
    Error(Nil) -> watches
  }
}

/// Whether progress restarted request `id`'s wait after the timer that fired
/// at `now` was set, which makes that timer stale. The ceiling's never is.
pub fn restarted(watches: Watches, id: Int, now: Int) -> Bool {
  case dict.get(watches.watched, id) {
    Ok(watched) -> now < watched.due && now < watched.ceiling
    Error(Nil) -> False
  }
}

/// Whether a message an HTTP worker heard on the response stream of `request`
/// may be handled. Progress counts only on the stream of the request its token
/// names, never on the server's own stream: a 2026-07-28 server's progress
/// "MUST relate to the originating client request" and is not delivered on the
/// listen stream (basic/transports/streamable-http), and a 2025-11-25 server's
/// SHOULD. A resumed stream is still its request's.
pub fn related(message: Incoming, request: Option(Int)) -> Bool {
  case message {
    jsonrpc.Notification("notifications/progress", params) ->
      case progress.notification(params) {
        Ok(#(token, _)) -> Some(token) == request
        Error(Nil) -> False
      }
    _ -> True
  }
}

/// Reports what a progress notification says to the request it names, when
/// it moves that request forward, and answers that request's id and its next
/// wait from `now`, `idle` again: its ceiling's timer still runs. Error for a
/// request that did not ask for progress, or an update that does not
/// advance.
pub fn progressed(
  watches: Watches,
  params: Dynamic,
  now: Int,
) -> Result(#(Watches, Int, Int), Nil) {
  use #(id, reported) <- result.try(progress.notification(params))
  use watched <- result.try(dict.get(watches.watched, id))
  use <- bool.guard(!progress.advances(watched.last, reported), Error(Nil))
  watched.report(reported)
  let due = now + albedo_clock.delay_ms(watched.idle)
  let watched = Watched(..watched, due:, last: Some(reported.progress))
  Ok(#(Watches(dict.insert(watches.watched, id, watched)), id, watched.idle))
}
