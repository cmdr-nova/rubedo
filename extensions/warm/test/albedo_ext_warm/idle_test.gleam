//// Drive the cache manager with real settings and a fake actor clock.

import albedo_ext_warm/extension as warm
import albedo_model as types
import albedo_sdk/compaction
import albedo_sdk/extension
import albedo_sdk/request_history
import albedo_sdk/settings
import gleam/dict
import gleam/erlang/process
import gleam/option.{None, Some}

fn prefix() -> extension.SentCall {
  extension.SentCall(
    types.Request(
      "model",
      None,
      [types.User("hello")],
      [],
      Some(4096),
      types.defaults,
    ),
    request_history.Prefix("head", 1, None, None, None),
    Some(types.Usage(120_000, 10, Some(99_000), Some(1000), None, None, None)),
    [
      types.CacheMark(types.ToolsSpan, 3600),
      types.CacheMark(types.SystemSpan, 600),
    ],
    "profile",
    "url",
    types.Responses,
    500,
    1000,
  )
}

fn config() -> warm.Config {
  let assert Ok(defaults) =
    settings.parse_section(dict.new(), warm.config_section())
  assert defaults == warm.Config(1024, False, 100_000, 600, 0)
  warm.Config(..defaults, compact: True)
}

pub fn short_or_unknown_cache_never_earns_a_fold_test() -> Nil {
  let call = prefix()
  let config = config()
  let short =
    extension.SentCall(..call, marks: [types.CacheMark(types.SystemSpan, 300)])
  assert warm.plan(short, None, config) == None
  assert warm.plan(extension.SentCall(..call, marks: []), None, config) == None
  assert warm.plan(call, None, warm.Config(..config, min_compact: 100_001))
    == None
  let assert Some(warm.Plan(cap: 0, compact: True, ..)) =
    warm.plan(short, None, warm.Config(..config, min_ttl: 300))
  let assert Some(warm.Plan(cap: 9, compact: True, ..)) =
    warm.plan(call, None, warm.Config(..config, before: 99))
  let assert Some(warm.Plan(compact: False, ..)) =
    warm.plan(short, None, warm.Config(..config, compact: False))
  Nil
}

fn drive(
  now: Int,
  config: warm.Config,
  state: warm.Warmer,
  handle: extension.Session,
  event: extension.SessionEvent,
) -> warm.Warmer {
  warm.step(
    warm.Env(fn() { now }, warm.plan(_, None, config)),
    state,
    warm.Observed(handle, event),
  )
}

fn start(config: warm.Config, handle: extension.Session) -> warm.Warmer {
  let state =
    drive(1000, config, warm.new(), handle, extension.CallSent(prefix()))
  drive(1000, config, state, handle, extension.TurnEnded(False))
}

fn session(
  out: process.Subject(extension.IdleRequest),
  ping: fn() -> Result(compaction.Answer, String),
) -> extension.Session {
  extension.Session(
    "s",
    fn(_, _) { ping() },
    fn(_) { Nil },
    fn() { False },
    process.send(out, _),
  )
}

pub fn two_hits_move_the_clock_then_compact_once_without_awaited_work_test() -> Nil {
  let out = process.new_subject()
  let pings = process.new_subject()
  let handle =
    session(out, fn() {
      process.send(pings, Nil)
      Ok(compaction.Answer(prefix().usage, Error("")))
    })
  let config = warm.Config(..config(), before: 2)
  let state = start(config, handle)
  let tick = fn(state, at) {
    let assert Ok(extension.IdleRequest(due_at, latest, extension.Notify(tag))) =
      process.receive(out, 0)
    assert at == due_at
    drive(at, config, state, handle, extension.IdleDue(tag, latest))
  }
  let state = tick(state, 541_000)
  let state = tick(state, 1_081_000)
  let state = tick(state, 1_591_000)
  assert process.receive(out, 0)
    == Ok(extension.IdleRequest(1_591_000, 1_620_999, extension.Compact))
  let _ =
    drive(1_591_000, config, state, handle, extension.IdleDue(0, 1_620_999))
  assert process.receive(pings, 0) == Ok(Nil)
  assert process.receive(pings, 0) == Ok(Nil)
  assert process.receive(pings, 0) == Error(Nil)
  assert process.receive(out, 0) == Error(Nil)
}

pub fn a_missed_or_failed_ping_never_leads_to_a_fold_test() -> Nil {
  let out = process.new_subject()
  let config = warm.Config(..config(), before: 1)
  let run = fn(answer) {
    let handle = session(out, fn() { answer })
    let state = start(config, handle)
    let assert Ok(extension.IdleRequest(at, latest, extension.Notify(tag))) =
      process.receive(out, 0)
    let _ = drive(at, config, state, handle, extension.IdleDue(tag, latest))
    assert process.receive(out, 0) == Error(Nil)
    Nil
  }
  run(Ok(compaction.Answer(None, Error(""))))
  run(Error("rate limited"))
}

pub fn unsuccessful_or_interrupted_turns_cannot_earn_a_fold_test() -> Nil {
  let out = process.new_subject()
  let handle = session(out, fn() { panic as "unexpected ping" })
  let config = config()
  let observe = drive(1000, config, _, handle, extension.TurnEnded(False))
  let state =
    drive(1000, config, warm.new(), handle, extension.CallSent(prefix()))
  let _cancelled = drive(1000, config, state, handle, extension.TurnEnded(True))
  let _failed =
    drive(1000, config, state, handle, extension.TurnFailed("provider failed"))
    |> observe
  let _stirred =
    drive(1000, config, state, handle, extension.Stirred) |> observe
  let _compacted =
    drive(1000, config, state, handle, extension.Compacted) |> observe
  assert process.receive(out, 0) == Error(Nil)
}

pub fn a_change_or_late_notification_cannot_spend_an_idle_fold_test() -> Nil {
  let out = process.new_subject()
  let handle = session(out, fn() { panic as "unexpected ping" })
  let config = config()
  let state = start(config, handle)
  let assert Ok(extension.IdleRequest(at, latest, extension.Notify(tag))) =
    process.receive(out, 0)
  let tick = extension.IdleDue(tag, latest)
  let _ = drive(at, warm.Config(..config, min_ttl: 601), state, handle, tick)
  let _ = drive(at, warm.Config(..config, compact: False), state, handle, tick)
  let _ = drive(latest + 1, config, state, handle, tick)
  let _ = drive(at, config, warm.new(), handle, extension.Restored(prefix(), 0))
  let stirred = drive(at, config, state, handle, extension.Stirred)
  let _ = drive(at, config, stirred, handle, tick)
  assert process.receive(out, 0) == Error(Nil)
  let _ = drive(at, config, state, handle, tick)
  assert process.receive(out, 0)
    == Ok(extension.IdleRequest(at, latest, extension.Compact))
}
