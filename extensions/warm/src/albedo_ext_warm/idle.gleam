//// Fold once before an idle cache goes cold. Unlike warming, the worker
//// needs no copy of the request and does not depend on a job waking it.

import albedo_clock
import albedo_ext_warm/extension as warm
import albedo_sdk/cache_ttl
import albedo_sdk/extension
import albedo_sdk/settings
import albedo_sdk/worker
import gleam/bool
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

pub fn extension() -> extension.Extension {
  extension.Extension(
    "idle-compact",
    "Compacts large idle conversations before their prompt cache expires",
    [],
    [
      extension.CachePolicyPlugin,
      extension.SettingsPlugin(settings.declaration(config())),
      extension.OwnedManagedPlugin(prepare),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn config() -> settings.Section(Int) {
  let minimum =
    settings.whole(
      "minCachedTokens",
      "smallest cache",
      "Minimum tokens read from or written to cache before an idle fold.",
      100_000,
      1,
      10_000_000,
    )
  settings.section(
    "idle-compact",
    "idle compaction",
    settings.ModelsAndCaching,
    [settings.field(minimum)],
    settings.value(minimum, decode.success),
    Ok,
  )
}

/// Only the timing and size of the most recent successful call are retained.
pub type Prefix {
  Prefix(
    profile: String,
    endpoint: String,
    model: String,
    marks: List(Int),
    cached: Int,
    started: Int,
    finished: Int,
    compact: fn(Int) -> Nil,
  )
}

pub type Message {
  Sent(Prefix)
  Ended
  Invalidate
  Ignore
  Due(Int)
}

fn observed(
  session: extension.Session,
  event: extension.SessionEvent,
) -> Message {
  case event {
    extension.CallSent(call) ->
      Sent(Prefix(
        call.profile,
        call.endpoint,
        call.request.model,
        list.map(call.marks, fn(mark) { mark.ttl_seconds }),
        warm.cached_prefix(call.usage),
        call.started_ms,
        call.finished_ms,
        session.compact_if_idle,
      ))
    extension.TurnEnded(False) -> Ended
    extension.TurnStarted(_)
    | extension.Stirred
    | extension.Compacted
    | extension.TurnFailed(_)
    | extension.TurnEnded(True) -> Invalidate
    // Restored is for sessions waiting on work, not permission to start
    // a new billable summary after a daemon restart.
    extension.Restored(..) | extension.Responding | extension.CallWriting(..) ->
      Ignore
  }
}

pub type Env {
  Env(
    now: fn() -> Int,
    minimum: fn() -> Option(Int),
    policy: fn(Prefix) -> Option(cache_ttl.Entry),
    arm: fn(Int, Message) -> fn() -> Nil,
  )
}

pub opaque type State {
  State(generation: Int, phase: Phase)
}

type Phase {
  Empty
  Pending(Prefix)
  Armed(Prefix, Int, Int, fn() -> Nil)
}

pub fn new() -> State {
  State(0, Empty)
}

fn prepare(
  preparation: extension.Preparation,
) -> Result(Option(extension.Owned), String) {
  worker.observer(
    preparation.owner,
    fn(running) {
      let env =
        Env(
          albedo_clock.system_ms,
          fn() { settings.load_section(config()) |> option.from_result },
          fn(p) { cache_ttl.for_call(p.profile, p.endpoint, p.model) },
          fn(delay, message) { warm.arm(worker.inbox(running), delay, message) },
        )
      serve(running, env, new())
    },
    observed,
    5000,
  )
  |> result.map(Some)
  |> result.replace_error("idle compaction observer did not start")
}

fn serve(running: worker.Running(Message), env: Env, state: State) -> Nil {
  case worker.receive(running) {
    Ok(message) -> serve(running, env, step(env, state, message))
    Error(Nil) -> Nil
  }
}

fn eligible(env: Env, prefix: Prefix) -> Bool {
  case env.minimum() {
    Some(minimum) -> prefix.cached >= minimum
    None -> False
  }
}

fn schedule(env: Env, generation: Int, prefix: Prefix) -> Phase {
  use <- bool.guard(!eligible(env, prefix), Empty)
  {
    let entry = env.policy(prefix)
    use seconds <- option.map(cache_ttl.lifetime(prefix.marks, entry))
    let anchor = case cache_ttl.from_start(entry) {
      True -> prefix.started
      False -> prefix.finished
    }
    // The host stops offering replay at 90%. Warming can afford to
    // start there, but a fold needs time to project and submit its request.
    let interval =
      albedo_clock.delay_ms(int.min(seconds * 850, warm.interval_ms(seconds)))
    let cutoff = albedo_clock.delay_ms(seconds * 900)
    let at = anchor + interval
    let latest = anchor + cutoff - 1
    let now = env.now()
    case now >= prefix.finished && now <= latest {
      True ->
        Armed(
          prefix,
          at,
          latest,
          env.arm(int.max(0, at - now), Due(generation)),
        )
      False -> Empty
    }
  }
  |> option.unwrap(Empty)
}

/// A timer can already be in the mailbox when it is cancelled. Only its
/// own generation can spend it, and only once, even on a failed fold.
pub fn step(env: Env, state: State, message: Message) -> State {
  let State(generation, phase) = state
  case message, phase {
    Sent(_), _ | Invalidate, _ -> {
      case phase {
        Armed(_, _, _, cancel) -> cancel()
        _ -> Nil
      }
      case message {
        Sent(prefix) -> State(generation + 1, Pending(prefix))
        _ -> State(generation + 1, Empty)
      }
    }
    Ended, Pending(prefix) ->
      State(generation, schedule(env, generation, prefix))
    Due(token), Armed(prefix, at, latest, _) if token == generation -> {
      let now = env.now()
      case now >= at && now <= latest && eligible(env, prefix) {
        True -> prefix.compact(latest)
        False -> Nil
      }
      State(generation, Empty)
    }
    _, _ -> state
  }
}
