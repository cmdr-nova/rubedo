//// One cache manager per session. A successful turn can earn a single
//// compaction before expiry, optionally preceded by a bounded run of pings.
//// Ordinary warming still requires awaited work and can resume after restart.

import albedo_clock
import albedo_model as types
import albedo_sdk/cache_ttl
import albedo_sdk/compaction
import albedo_sdk/extension
import albedo_sdk/settings
import albedo_sdk/worker
import gleam/bool
import gleam/dynamic/decode
import gleam/float
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub fn extension() -> extension.Extension {
  extension.Extension(
    "warm",
    "Manages the prompt cache by warming it or compacting idle conversations before expiry",
    [],
    [
      extension.SettingsPlugin(settings.declaration(config_section())),
      extension.OwnedManagedPlugin(prepare),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

/// The `warm` owner and its original threshold stay valid on upgrade.
pub type Config {
  Config(
    min_cached: Int,
    compact: Bool,
    min_compact: Int,
    min_ttl: Int,
    before: Int,
  )
}

pub fn config_section() -> settings.Section(Config) {
  let minimum =
    settings.whole(
      "minCachedTokens",
      "warming threshold",
      "Minimum cached tokens for a warming ping.",
      1024,
      0,
      10_000_000,
    )
  let compact =
    settings.toggle(
      "idleCompact",
      "idle compaction",
      "On: compact before expiry instead of ongoing cache warming. Off: disable idle compaction and warm only while waiting for work. Both can spend provider usage.",
      False,
    )
  let tokens =
    settings.whole(
      "compactMinCachedTokens",
      "compaction threshold",
      "Minimum tokens read from or written to cache before an idle fold.",
      100_000,
      1,
      10_000_000,
    )
  let ttl =
    settings.whole(
      "minTtlSeconds",
      "minimum TTL for compaction",
      "Skip idle compaction for cache lifetimes shorter than this many seconds.",
      600,
      1,
      31_536_000,
    )
  let pings =
    settings.whole(
      "pingsBeforeCompact",
      "pings before compaction",
      "Warm up to this many times before folding, even without pending work. Zero folds before the first expiry. The cost cap still applies.",
      0,
      0,
      1000,
    )
  let decoder = {
    use minimum <- settings.value(minimum)
    use compact <- settings.value(compact)
    use tokens <- settings.value(tokens)
    use ttl <- settings.value(ttl)
    use pings <- settings.value(pings)
    decode.success(Config(minimum, compact, tokens, ttl, pings))
  }
  settings.section(
    "warm",
    "cache management",
    settings.ModelsAndCaching,
    [
      settings.field(minimum),
      settings.field(compact),
      settings.field(tokens),
      settings.field(ttl),
      settings.field(pings),
    ],
    decoder,
    Ok,
  )
}

/// `fresh` means a call belongs to this turn, not an earlier turn or a
/// restore. `armed` records the plan to revalidate before spending anything.
pub opaque type Warmer {
  Warmer(
    sent: Option(extension.SentCall),
    generation: Int,
    pings: Int,
    fresh: Bool,
    armed: Option(Plan),
  )
}

pub fn new() -> Warmer {
  Warmer(None, 0, 0, False, None)
}

pub type Message {
  Observed(extension.Session, extension.SessionEvent)
}

pub type Plan {
  Plan(ttl_ms: Int, interval_ms: Int, cap: Int, from_start: Bool, compact: Bool)
}

pub type Env {
  Env(now: fn() -> Int, plan: fn(extension.SentCall) -> Option(Plan))
}

fn prepare(
  preparation: extension.Preparation,
) -> Result(Option(extension.Owned), String) {
  worker.observer(
    preparation.owner,
    fn(running) { serve(running, Env(albedo_clock.system_ms, plan_for), new()) },
    Observed,
    5000,
  )
  |> result.map(Some)
  |> result.replace_error("the cache manager did not start")
}

fn serve(running: worker.Running(Message), env: Env, warmer: Warmer) -> Nil {
  case worker.receive(running) {
    Ok(message) -> serve(running, env, step(env, warmer, message))
    Error(Nil) -> Nil
  }
}

/// Only use the latest event's handle. In particular a failed turn can
/// leave an older request worth warming, but its old handle is stale.
pub fn step(env: Env, warmer: Warmer, message: Message) -> Warmer {
  let Observed(handle, event) = message
  case event {
    extension.CallSent(call) ->
      Warmer(Some(call), warmer.generation, 0, True, None)
    extension.Stirred ->
      Warmer(
        ..warmer,
        generation: warmer.generation + 1,
        fresh: False,
        armed: None,
      )
    extension.Compacted -> Warmer(..new(), generation: warmer.generation + 1)
    extension.TurnStarted(_)
    | extension.TurnFailed(_)
    | extension.TurnEnded(True) -> Warmer(..warmer, fresh: False, armed: None)
    extension.Restored(call, pings) -> restore(env, warmer, handle, call, pings)
    extension.TurnEnded(False) -> arm_turn(env, warmer, handle)
    extension.IdleDue(generation, latest_ms) -> {
      use <- bool.guard(generation != warmer.generation, warmer)
      let disarmed = Warmer(..warmer, armed: None)
      case warmer.sent, warmer.armed {
        Some(call), Some(plan) ->
          due(env, disarmed, handle, call, plan, latest_ms)
        _, _ -> disarmed
      }
    }
    extension.Responding | extension.CallWriting(..) -> warmer
  }
}

/// Only ordinary warming resumes after restart. A restored request does
/// not prove that the user left a successfully completed turn idle.
fn restore(
  env: Env,
  warmer: Warmer,
  handle: extension.Session,
  call: extension.SentCall,
  pings: Int,
) -> Warmer {
  case warmer.sent, env.plan(call) {
    None, Some(Plan(compact: False, cap:, ..) as plan) if pings < cap ->
      schedule(handle, Warmer(..warmer, sent: Some(call), pings:), call, plan)
    _, _ -> warmer
  }
}

fn arm_turn(env: Env, warmer: Warmer, handle: extension.Session) -> Warmer {
  case warmer.sent {
    None -> warmer
    Some(call) ->
      case env.plan(call) {
        Some(plan) -> schedule(handle, warmer, call, plan)
        None -> warmer
      }
  }
}

/// Both modes anchor at the latest send (including a successful warm hit).
/// Folds need extra headroom: the host stops offering replay at 90%.
fn schedule(
  handle: extension.Session,
  warmer: Warmer,
  call: extension.SentCall,
  plan: Plan,
) -> Warmer {
  use <- bool.guard(plan.compact && !warmer.fresh, Warmer(..warmer, sent: None))
  let fold = warmer.pings >= plan.cap
  use <- bool.guard(fold && !plan.compact, warmer)
  let anchor = case plan.from_start {
    True -> call.started_ms
    False -> call.finished_ms
  }
  let interval = case fold {
    True -> int.min(plan.interval_ms, plan.ttl_ms * 85 / 100)
    False -> plan.interval_ms
  }
  let at = anchor + interval
  let latest = case fold {
    True -> anchor + plan.ttl_ms * 90 / 100 - 1
    False -> latest_ms(at, plan.ttl_ms, interval)
  }
  handle.after_idle(extension.IdleRequest(
    at,
    latest,
    extension.Notify(warmer.generation),
  ))
  Warmer(..warmer, armed: Some(plan))
}

/// Re-read settings off the actor. A changed plan cannot turn an already
/// scheduled ping into permission to compact (or vice versa).
fn due(
  env: Env,
  warmer: Warmer,
  handle: extension.Session,
  call: extension.SentCall,
  plan: Plan,
  latest: Int,
) -> Warmer {
  use <- bool.guard(env.plan(call) != Some(plan) || env.now() > latest, warmer)
  case plan.compact, warmer.pings >= plan.cap {
    True, True -> {
      handle.after_idle(extension.IdleRequest(
        env.now(),
        latest,
        extension.Compact,
      ))
      Warmer(..warmer, sent: None, fresh: False)
    }
    False, _ -> {
      use <- bool.guard(!handle.awaited() || env.now() > latest, warmer)
      ping(env, warmer, handle, call, plan)
    }
    True, False -> ping(env, warmer, handle, call, plan)
  }
}

/// A failed ping or a cold read ends the sequence, including any final fold.
fn ping(
  env: Env,
  warmer: Warmer,
  handle: extension.Session,
  call: extension.SentCall,
  plan: Plan,
) -> Warmer {
  let started = env.now()
  let request =
    types.background_request(
      call.request,
      ping_budget(call.protocol, call.request.model),
      None,
    )
  let outcome = handle.call(request, call.prefix)
  let warmer = Warmer(..warmer, pings: warmer.pings + 1)
  case outcome {
    Ok(compaction.Answer(usage:, ..)) -> {
      let sent =
        extension.SentCall(..call, started_ms: started, finished_ms: env.now())
      let warmer = Warmer(..warmer, sent: Some(sent))
      case cache_lost(call, usage) {
        True -> warmer
        False -> schedule(handle, warmer, sent, plan)
      }
    }
    Error(_) -> warmer
  }
}

/// Budgeted Claude thinking needs 1024 thinking tokens and 4000 for output.
fn ping_budget(protocol: types.Protocol, model: String) -> Int {
  case protocol, string.contains(string.lowercase(model), "claude") {
    types.Responses, _ -> 16
    types.ChatCompletions, True -> 5024
    types.ChatCompletions, False -> 1
  }
}

fn plan_for(call: extension.SentCall) -> Option(Plan) {
  use config <- option.then(
    settings.load_section(config_section()) |> option.from_result,
  )
  plan(
    call,
    cache_ttl.for_call(call.profile, call.endpoint, call.request.model),
    config,
  )
}

/// A short or unknown TTL never earns a fold. The warm-only default is
/// unaffected by the compaction thresholds. Even explicit pings are capped
/// at the break-even point and respect the original warming threshold.
pub fn plan(
  sent: extension.SentCall,
  entry: Option(cache_ttl.Entry),
  config: Config,
) -> Option(Plan) {
  use #(seconds, write, read, from_start) <- option.then(resolution(sent, entry))
  let cached = cached_prefix(sent.usage)
  let allowed = case cached < config.min_cached {
    True -> 0
    False -> cap(write, read)
  }
  let limit = case config.compact {
    False -> allowed
    True -> int.min(allowed, config.before)
  }
  case config.compact {
    False if limit == 0 -> None
    True if seconds < config.min_ttl || cached < config.min_compact -> None
    _ ->
      Some(Plan(
        albedo_clock.delay_ms(seconds * 1000),
        albedo_clock.delay_ms(interval_ms(seconds)),
        limit,
        from_start,
        config.compact,
      ))
  }
}

/// The clock to beat, with the prices of reading it and letting it go cold:
/// `#(ttl seconds, write multiplier, read multiplier, counts from send start)`.
fn resolution(
  sent: extension.SentCall,
  entry: Option(cache_ttl.Entry),
) -> Option(#(Int, Float, Float, Bool)) {
  let read = case entry {
    Some(entry) ->
      entry.read
      |> option.map(fn(price) {
        case price >. 0.0 {
          True -> price
          False -> default_read
        }
      })
      |> option.unwrap(default_read)
    None -> default_read
  }
  let from_start = cache_ttl.from_start(entry)
  case marks_ttl(sent) {
    // The request asked for explicit cache entries: the shortest of them is
    // the clock, and its matching tier prices the write.
    Some(ttl_seconds) -> {
      let write = tier_write(entry, ttl_seconds)
      Some(#(ttl_seconds, write, read, from_start))
    }
    // No marks: the provider caches on its own, so only the table knows, and
    // only while its policy has a clock a ping can push back.
    None ->
      entry
      |> option.then(cache_ttl.clock_tier)
      |> option.map(fn(tier) {
        #(
          tier.seconds,
          option.unwrap(tier.write, default_write),
          read,
          from_start,
        )
      })
  }
}

const default_read = 0.1

const default_write = 1.0

/// The shortest TTL the request's cache marks ask for, when it asked for
/// any: the clock a ping has to beat.
fn marks_ttl(sent: extension.SentCall) -> Option(Int) {
  list.fold(sent.marks, None, fn(shortest, mark) {
    case shortest {
      None -> Some(mark.ttl_seconds)
      Some(seconds) -> Some(int.min(seconds, mark.ttl_seconds))
    }
  })
}

/// The write multiplier of the tier matching `ttl_seconds`, when the entry
/// prices one; the default prices a rewrite at parity.
fn tier_write(entry: Option(cache_ttl.Entry), ttl_seconds: Int) -> Float {
  case entry {
    Some(entry) ->
      case entry.tiers {
        Some(tiers) ->
          list.find(tiers, fn(tier) { tier.seconds == ttl_seconds })
          |> result.map(fn(tier) { option.unwrap(tier.write, default_write) })
          |> result.unwrap(default_write)
        None -> default_write
      }
    None -> default_write
  }
}

/// What a ping needs after it goes out to land before the cache expires: the
/// request's flight to the provider.
const landing_ms = 5000

/// Scheduler jitter does not shrink with the TTL, so a tick this late is a
/// loaded machine, not a sleeping one: the grace never drops below it. Real
/// TTLs leave tens of seconds; it is the short fixture TTL it is for.
const jitter_floor_ms = 2000

/// The last moment a ping due at `at` still goes out: the margin the interval
/// leaves before the cache expires, less the ping's landing time, but at
/// least the jitter floor. Later than that the cache is probably gone and a
/// ping would pay for a rewrite; earlier, dropping the tick would let a cache
/// that is still alive expire.
pub fn latest_ms(at: Int, ttl_ms: Int, interval_ms: Int) -> Int {
  at + int.max(ttl_ms - interval_ms - landing_ms, jitter_floor_ms)
}

/// Ping at the smaller of ten percent and ten seconds under the TTL, so the
/// entry is always refreshed with time to spare.
fn interval_ms(ttl_seconds: Int) -> Int {
  let margin = { ttl_seconds - 10 } * 1000
  case ttl_seconds > 10 {
    True -> int.min(ttl_seconds * 900, margin)
    False -> ttl_seconds * 900
  }
}

/// Ski rental: a warm cache bills the next turn about `read × cached` input,
/// a cold one about `write × cached`, and each ping costs another
/// `read × cached`. So `n` pings pay for themselves while
/// `(n + 1) × read ≤ write`: at most `floor(write / read) − 1` of them. A
/// write priced under twice the read means warming never does.
fn cap(write: Float, read: Float) -> Int {
  int.max(0, float.truncate(float.floor(write /. read)) - 1)
}

/// Tokens the last turn found in the cache: what it read plus what it wrote.
/// An unreported count is zero, which keeps a first write-only turn warmable.
fn cached_prefix(usage: Option(types.Usage)) -> Int {
  case usage {
    Some(types.Usage(
      cached_input_tokens: cached,
      cache_creation_tokens: creation,
      ..,
    )) -> option.unwrap(cached, 0) + option.unwrap(creation, 0)
    None -> 0
  }
}

/// Whether a ping found the cache gone although the turn it repeats read or
/// wrote one.
fn cache_lost(sent: extension.SentCall, ping: Option(types.Usage)) -> Bool {
  let hit = case ping {
    Some(types.Usage(cached_input_tokens: Some(count), ..)) -> count
    _ -> 0
  }
  case hit > 0 {
    True -> False
    False -> cached_prefix(sent.usage) > 0
  }
}
