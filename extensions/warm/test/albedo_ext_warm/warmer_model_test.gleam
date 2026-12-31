//// The warmer as a state machine (extensions/warm/README.md), driven
//// through `extension.step` with a fake clock, timers, session and pings.
//// Generated runs mix turn calls, activity, compactions, restores, the clock,
//// whether work is awaited, and how pings come back, and every ping the
//// warmer sends is checked against what the contract allows at that moment:
////
//// - it repeats the call the session last sent (or rebuilt), with the
////   smallest output budget and no patience, and none follows a compaction
////   until a new call;
//// - it goes out only while work is awaited, at most `cap` per idle stretch,
////   at least an interval after the latest answered send of the prefix;
//// - a tick from before new activity, or one that fires past its last
////   moment, sends nothing;
//// - a failed ping, or one that finds the cache gone, ends the stretch.

import albedo_ext_warm/extension as warm
import albedo_model as types
import albedo_property
import albedo_sdk/compaction
import albedo_sdk/extension
import albedo_sdk/request_history
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import qcheck

const ttl_ms = 10_000

const interval_ms = 9000

type Outcome {
  Hit
  Miss
  Fail
}

/// The session's events come in its order: a turn stirs the session as it
/// starts, may send a call, and ends; a restart's restore and a compaction
/// come between turns.
type Op {
  /// A turn that sent call `index` (0 is warmable, 1 is not) or none.
  Turn(sent: Option(Int), cancelled: Bool)
  Stir
  Compact
  /// A restart rebuilt call `index` with `pings` already spent.
  Restore(index: Int, pings: Int)
  /// The clock moves on and the timers due by then fire.
  Advance(ms: Int)
  Await(Bool)
  Answer(Outcome)
  /// Deliver every timer due by now, in order.
  Fire
}

fn op() -> qcheck.Generator(Op) {
  let sent =
    qcheck.from_weighted_generators(#(3, qcheck.return(Some(0))), [
      #(1, qcheck.return(Some(1))),
      #(2, qcheck.return(None)),
    ])
  let cancelled =
    qcheck.from_weighted_generators(#(4, qcheck.return(False)), [
      #(1, qcheck.return(True)),
    ])
  qcheck.from_weighted_generators(#(2, qcheck.map2(sent, cancelled, Turn)), [
    #(1, qcheck.return(Stir)),
    #(3, qcheck.return(Compact)),
    #(
      1,
      qcheck.map2(qcheck.bounded_int(0, 1), qcheck.bounded_int(0, 3), Restore),
    ),
    #(
      6,
      qcheck.map(
        // Mostly onto the next ping's window, sometimes short of it or past
        // its last moment.
        qcheck.from_weighted_generators(#(3, qcheck.return(9000)), [
          #(2, qcheck.return(10_000)),
          #(1, qcheck.return(500)),
          #(1, qcheck.return(2000)),
          #(1, qcheck.return(12_000)),
        ]),
        Advance,
      ),
    ),
    #(1, qcheck.map(qcheck.bool(), Await)),
    #(
      2,
      qcheck.map(
        qcheck.from_generators(qcheck.return(Hit), [
          qcheck.return(Miss),
          qcheck.return(Fail),
        ]),
        Answer,
      ),
    ),
    #(1, qcheck.return(Fire)),
  ])
}

type Case {
  Case(cap: Int, from_start: Bool, ops: List(Op))
}

fn case_() -> qcheck.Generator(Case) {
  qcheck.map3(
    qcheck.bounded_int(1, 3),
    qcheck.bool(),
    qcheck.generic_list(op(), qcheck.bounded_int(5, 40)),
    Case,
  )
}

// ---- the fake world ---------------------------------------------------------

@external(erlang, "atomics", "new")
fn atomics(arity: Int, options: List(Nil)) -> Cells

@external(erlang, "atomics", "put")
fn put(cells: Cells, index: Int, value: Int) -> Nil

@external(erlang, "atomics", "get")
fn get(cells: Cells, index: Int) -> Int

type Cells

/// Cell 1 is the clock, 2 whether work is awaited (1 or 0), 3 how the next
/// ping answers.
type World {
  World(
    cells: Cells,
    timers: Subject(#(Int, extension.IdleRequest)),
    pings: Subject(#(Int, types.Request)),
  )
}

fn outcome_code(outcome: Outcome) -> Int {
  case outcome {
    Hit -> 0
    Miss -> 1
    Fail -> 2
  }
}

fn usage(cached: Int) -> types.Usage {
  types.Usage(
    input_tokens: 4000,
    output_tokens: 10,
    cached_input_tokens: Some(cached),
    cache_creation_tokens: None,
    cache_write_5m_tokens: None,
    cache_write_1h_tokens: None,
    reasoning_tokens: None,
  )
}

fn session(world: World) -> extension.Session {
  extension.Session(
    id: "session",
    call: fn(request, _prefix) {
      process.send(world.pings, #(get(world.cells, 1), request))
      case get(world.cells, 3) {
        0 -> Ok(compaction.Answer(Some(usage(2000)), Error("")))
        1 -> Ok(compaction.Answer(Some(usage(0)), Error("")))
        _ -> Error("rate limited")
      }
    },
    refresh: fn(_) { Nil },
    after_idle: fn(req) { process.send(world.timers, #(req.at_ms, req)) },
    awaited: fn() { get(world.cells, 2) == 1 },
  )
}

/// Call `index` as sent at `at`.
fn call(index: Int, at: Int) -> extension.SentCall {
  extension.SentCall(
    request: types.Request(
      model: "model-" <> int.to_string(index),
      instructions: None,
      input: [types.User("hello " <> int.to_string(index))],
      tools: [],
      max_output_tokens: Some(4096),
      options: types.Options(..types.defaults, patient: True),
    ),
    prefix: request_history.Prefix("head", 1, None, None, None),
    usage: Some(usage(2000)),
    marks: [],
    profile: case index {
      0 -> "warm"
      _ -> "cold"
    },
    endpoint: "https://example.invalid",
    protocol: types.Responses,
    started_ms: at,
    finished_ms: at,
  )
}

/// What a ping repeating `call` sends.
fn ping_of(call: extension.SentCall) -> types.Request {
  types.Request(
    ..call.request,
    max_output_tokens: Some(16),
    options: types.Options(..call.request.options, patient: False),
  )
}

// ---- the model --------------------------------------------------------------

/// What the contract says the warmer holds: the call it repeats, the
/// generation, the pings this stretch spent, whether a failed or cold ping
/// ended the stretch, and when the last send or ping went out.
type Model {
  Model(
    cap: Int,
    sent: Option(extension.SentCall),
    generation: Int,
    pings: Int,
    ended: Bool,
    anchor: Int,
  )
}

/// Every ping `world` recorded since the last drain, oldest first.
fn drain(subject: Subject(a), acc: List(a)) -> List(a) {
  case process.receive(subject, 0) {
    Ok(item) -> drain(subject, [item, ..acc])
    Error(Nil) -> list.reverse(acc)
  }
}

fn no_ping(world: World, what: String) -> Nil {
  case drain(world.pings, []) {
    [] -> Nil
    _ -> panic as { "a ping went out on " <> what }
  }
}

fn run(case_: Case, counts: Cells) -> Nil {
  let Case(cap:, from_start:, ops:) = case_
  let world =
    World(atomics(3, []), process.new_subject(), process.new_subject())
  put(world.cells, 1, 1_000_000)
  put(world.cells, 2, 1)
  let plan = warm.Plan(ttl_ms:, interval_ms:, cap:, from_start:, compact: False)
  let env =
    warm.Env(now: fn() { get(world.cells, 1) }, plan: fn(call) {
      case call.profile {
        "warm" -> Some(plan)
        _ -> None
      }
    })
  let handle = session(world)
  let observe = fn(warmer, event) {
    warm.step(env, warmer, warm.Observed(handle, event))
  }
  let start = #(warm.new(), Model(cap, None, 0, 0, False, 0), [])
  let _ =
    list.fold(ops, start, fn(state, op) {
      model_step(world, env, counts, observe, state, op)
    })
  Nil
}

fn model_turn(
  world: World,
  observe: fn(warm.Warmer, extension.SessionEvent) -> warm.Warmer,
  warmer: warm.Warmer,
  model: Model,
  timers: List(#(Int, extension.IdleRequest)),
  sent: Option(Int),
  cancelled: Bool,
  now: Int,
) -> #(warm.Warmer, Model, List(#(Int, extension.IdleRequest))) {
  let warmer = observe(warmer, extension.Stirred)
  let model = Model(..model, generation: model.generation + 1)
  let #(warmer, model) = case sent {
    Some(index) -> {
      let call = call(index, now)
      #(
        observe(warmer, extension.CallSent(call)),
        Model(..model, sent: Some(call), pings: 0, ended: False, anchor: now),
      )
    }
    None -> #(warmer, model)
  }
  let warmer = observe(warmer, extension.TurnEnded(cancelled))
  no_ping(world, "a turn")
  case cancelled {
    True -> #(warmer, model, timers)
    False -> #(warmer, Model(..model, ended: False), timers)
  }
}

fn model_step(
  world: World,
  env: warm.Env,
  counts: Cells,
  observe: fn(warm.Warmer, extension.SessionEvent) -> warm.Warmer,
  state: #(warm.Warmer, Model, List(#(Int, extension.IdleRequest))),
  op: Op,
) -> #(warm.Warmer, Model, List(#(Int, extension.IdleRequest))) {
  let #(warmer, model, timers) = state
  let now = get(world.cells, 1)
  let timers = list.append(timers, drain(world.timers, []))
  case op {
    Turn(sent, cancelled) ->
      model_turn(world, observe, warmer, model, timers, sent, cancelled, now)
    Stir -> {
      let warmer = observe(warmer, extension.Stirred)
      no_ping(world, "activity")
      #(warmer, Model(..model, generation: model.generation + 1), timers)
    }
    Compact -> {
      let warmer = observe(warmer, extension.Compacted)
      no_ping(world, "a compaction")
      #(
        warmer,
        Model(..model, sent: None, generation: model.generation + 1, pings: 0),
        timers,
      )
    }
    Restore(index, pings) -> {
      let call = call(index, now)
      let warmer = observe(warmer, extension.Restored(call, pings))
      no_ping(world, "a restore")
      case model.sent, index, pings < model.cap {
        None, 0, True -> #(
          warmer,
          Model(..model, sent: Some(call), pings:, ended: False, anchor: now),
          timers,
        )
        _, _, _ -> #(warmer, model, timers)
      }
    }
    Advance(ms) -> {
      put(world.cells, 1, now + ms)
      fire(world, env, counts, warmer, model, timers)
    }
    Await(awaited) -> {
      put(world.cells, 2, case awaited {
        True -> 1
        False -> 0
      })
      #(warmer, model, timers)
    }
    Answer(outcome) -> {
      put(world.cells, 3, outcome_code(outcome))
      #(warmer, model, timers)
    }
    Fire -> fire(world, env, counts, warmer, model, timers)
  }
}

/// Deliver the due timers in time order, checking each ping a tick sends.
fn fire(
  world: World,
  env: warm.Env,
  counts: Cells,
  warmer: warm.Warmer,
  model: Model,
  timers: List(#(Int, extension.IdleRequest)),
) -> #(warm.Warmer, Model, List(#(Int, extension.IdleRequest))) {
  let now = get(world.cells, 1)
  let timers = list.append(timers, drain(world.timers, []))
  let #(due, later) = list.partition(timers, fn(timer) { timer.0 <= now })
  case list.sort(due, fn(a, b) { int.compare(a.0, b.0) }) {
    [] -> #(warmer, model, later)
    [#(_, message), ..rest] -> {
      let warmer = {
        let assert extension.Notify(tag) = message.action
        warm.step(
          env,
          warmer,
          warm.Observed(
            session(world),
            extension.IdleDue(tag, message.latest_ms),
          ),
        )
      }
      let model = case drain(world.pings, []), message {
        [], _ -> model
        [#(at, request)],
          extension.IdleRequest(_, latest_ms, extension.Notify(generation))
        -> check(world, counts, model, at, request, generation, latest_ms)
        _, _ -> panic as "a tick sent more than one ping"
      }
      fire(world, env, counts, warmer, model, list.append(rest, later))
    }
  }
}

fn check(
  world: World,
  counts: Cells,
  model: Model,
  at: Int,
  request: types.Request,
  generation: Int,
  latest_ms: Int,
) -> Model {
  let assert Some(call) = model.sent as "a ping went out with no call to repeat"
  assert request == ping_of(call)
  assert get(world.cells, 2) == 1
  assert generation == model.generation
  assert at <= latest_ms
  assert !model.ended
  assert at >= model.anchor + interval_ms
  assert call.profile == "warm"
  let pings = model.pings + 1
  assert pings <= model.cap
  put(counts, 1, get(counts, 1) + 1)
  // An answered ping is the latest send of the prefix; a failed one may not
  // have reached the provider.
  let #(ended, anchor) = case get(world.cells, 3) {
    0 -> #(pings >= model.cap, at)
    1 -> #(True, at)
    _ -> #(True, model.anchor)
  }
  Model(..model, pings:, ended:, anchor:)
}

/// Each generated run is checked as it goes; the count of pings across the
/// runs shows the generator reaches the warmer's sending paths.
pub fn every_ping_is_one_the_contract_allows_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  let counts = atomics(1, [])
  albedo_property.run(1500, case_(), fn(generated) { run(generated, counts) })
  assert get(counts, 1) > 300
}
