//// Rate-limiting and idempotency guard for outbound macOS Messages sends.
////
//// The state transitions are pure so they can be property-tested directly.
//// At runtime, one unnamed OTP actor started by the extension owns the state
//// and stops cleanly before storage closes.

import albedo_clock
import albedo_process
import albedo_process/actor_call
import gleam/bool
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result

/// Rolling window for send rate limiting (1 hour in milliseconds).
pub const window_ms = 3_600_000

/// Maximum remembered idempotency receipts per daemon.
const max_receipts = 512

const call_timeout_ms = 5000

/// Identifies an idempotent send within one session.
pub type ReceiptKey {
  ReceiptKey(session: String, key: String)
}

/// Stored outcome of an idempotent send.
pub type ReceiptOutcome {
  Sent(receipt: Json)
  Uncertain(reason: String)
}

/// One remembered idempotency entry.
pub type ReceiptEntry {
  ReceiptEntry(fingerprint: String, outcome: ReceiptOutcome)
}

/// Pure guard state.
pub type State {
  State(
    /// Monotonic millisecond timestamps of reserved/completed sends in the window.
    sends: List(Int),
    /// Bounded newest-first idempotency receipts.
    receipts: List(#(ReceiptKey, ReceiptEntry)),
    /// Keys currently sending so concurrent retries cannot double-send.
    in_flight: List(#(ReceiptKey, String)),
  )
}

/// Outcome of requesting a send reservation.
pub type Reservation {
  Proceed(slot_ms: Int)
  Cached(receipt: Json)
  PreviousUncertain(reason: String)
  KeyConflict
  InFlight
  RateLimited(limit: Int)
}

/// Opaque handle to the running guard actor.
pub opaque type Guard {
  Guard(subject: Subject(Message))
}

type Message {
  Reserve(
    now_ms: Int,
    max_per_hour: Int,
    session: String,
    key: Option(String),
    fingerprint: String,
    reply: Subject(Reservation),
  )
  Commit(
    session: String,
    key: Option(String),
    fingerprint: String,
    receipt: Json,
  )
  FailUncertain(
    session: String,
    key: Option(String),
    fingerprint: String,
    reason: String,
  )
  Release(session: String, key: Option(String), slot_ms: Int)
  Stop(reply: Subject(Nil))
}

/// An empty guard state.
pub fn empty() -> State {
  State(sends: [], receipts: [], in_flight: [])
}

/// Starts the unnamed guard actor and returns its handle plus a stop callback.
pub fn start() -> Result(#(Guard, fn() -> Nil), String) {
  use started <- result.map(
    actor.new(empty())
    |> actor.on_message(handle_message)
    |> actor.start
    |> result.map_error(fn(err) {
      "could not start macOS Messages send guard: "
      <> albedo_process.describe_start_error(err)
    }),
  )
  let guard = Guard(started.data)
  let stop = fn() {
    case
      actor_call.try_call(started.data, waiting: call_timeout_ms, sending: Stop)
    {
      Ok(Nil) | Error(_) -> Nil
    }
  }
  #(guard, stop)
}

/// Requests permission to execute an outbound send.
pub fn request_send(
  guard: Guard,
  max_per_hour: Int,
  session: String,
  key: Option(String),
  fingerprint: String,
) -> Result(Reservation, String) {
  let now_ms = albedo_clock.monotonic_ms()
  actor_call.try_call(guard.subject, waiting: call_timeout_ms, sending: Reserve(
    now_ms,
    max_per_hour,
    session,
    key,
    fingerprint,
    _,
  ))
  |> result.replace_error("macOS Messages send guard is unavailable")
}

/// Records a completed send and caches its receipt when `key` is set.
pub fn record_sent(
  guard: Guard,
  session: String,
  key: Option(String),
  fingerprint: String,
  receipt: Json,
) -> Nil {
  process.send(guard.subject, Commit(session, key, fingerprint, receipt))
}

/// Records an uncertain failure, retaining the rate-limit slot and blocking
/// blind retries under the same key.
pub fn record_uncertain(
  guard: Guard,
  session: String,
  key: Option(String),
  fingerprint: String,
  reason: String,
) -> Nil {
  process.send(guard.subject, FailUncertain(session, key, fingerprint, reason))
}

/// Releases an unused reservation after a definite pre-send failure.
pub fn release_send(
  guard: Guard,
  session: String,
  key: Option(String),
  slot_ms: Int,
) -> Nil {
  process.send(guard.subject, Release(session, key, slot_ms))
}

fn handle_message(
  state: State,
  message: Message,
) -> actor.Next(State, Message) {
  case message {
    Reserve(now_ms, max_per_hour, session, key, fingerprint, reply) -> {
      let #(next, decision) =
        reserve(state, now_ms, max_per_hour, session, key, fingerprint)
      process.send(reply, decision)
      actor.continue(next)
    }
    Commit(session, key, fingerprint, receipt) ->
      actor.continue(commit(state, session, key, fingerprint, receipt))
    FailUncertain(session, key, fingerprint, reason) ->
      actor.continue(fail_uncertain(state, session, key, fingerprint, reason))
    Release(session, key, slot_ms) ->
      actor.continue(release(state, session, key, slot_ms))
    Stop(reply) -> {
      process.send(reply, Nil)
      actor.stop()
    }
  }
}

/// Pure reservation check for idempotency, in-flight deduplication, and
/// rolling-hour rate limiting.
pub fn reserve(
  state: State,
  now_ms: Int,
  max_per_hour: Int,
  session: String,
  key: Option(String),
  fingerprint: String,
) -> #(State, Reservation) {
  let active = prune_sends(state.sends, now_ms)
  let state = State(..state, sends: active)
  case key {
    Some(value) ->
      reserve_keyed(
        state,
        now_ms,
        max_per_hour,
        ReceiptKey(session, value),
        fingerprint,
      )
    None -> reserve_slot(state, now_ms, max_per_hour, None, fingerprint)
  }
}

fn reserve_keyed(
  state: State,
  now_ms: Int,
  max_per_hour: Int,
  receipt_key: ReceiptKey,
  fingerprint: String,
) -> #(State, Reservation) {
  case list.key_find(state.receipts, receipt_key) {
    Ok(ReceiptEntry(saved, Sent(receipt))) if saved == fingerprint -> #(
      state,
      Cached(receipt),
    )
    Ok(ReceiptEntry(saved, Uncertain(reason))) if saved == fingerprint -> #(
      state,
      PreviousUncertain(reason),
    )
    Ok(_) -> #(state, KeyConflict)
    Error(_) ->
      case list.key_find(state.in_flight, receipt_key) {
        Ok(saved) if saved == fingerprint -> #(state, InFlight)
        Ok(_) -> #(state, KeyConflict)
        Error(_) ->
          reserve_slot(
            state,
            now_ms,
            max_per_hour,
            Some(receipt_key),
            fingerprint,
          )
      }
  }
}

fn reserve_slot(
  state: State,
  now_ms: Int,
  max_per_hour: Int,
  receipt_key: Option(ReceiptKey),
  fingerprint: String,
) -> #(State, Reservation) {
  use <- bool.guard(list.length(state.sends) >= int.max(1, max_per_hour), #(
    state,
    RateLimited(max_per_hour),
  ))
  let in_flight = case receipt_key {
    Some(key) -> [#(key, fingerprint), ..state.in_flight]
    None -> state.in_flight
  }
  #(State(..state, sends: [now_ms, ..state.sends], in_flight:), Proceed(now_ms))
}

/// Pure commit transition: removes the in-flight marker and stores the receipt
/// when `key` is set.
pub fn commit(
  state: State,
  session: String,
  key: Option(String),
  fingerprint: String,
  receipt: Json,
) -> State {
  finish_keyed(state, session, key, fingerprint, Sent(receipt))
}

/// Pure uncertain-failure transition: removes the in-flight marker, keeps the
/// rate-limit slot, and records an uncertain outcome when `key` is set.
pub fn fail_uncertain(
  state: State,
  session: String,
  key: Option(String),
  fingerprint: String,
  reason: String,
) -> State {
  finish_keyed(state, session, key, fingerprint, Uncertain(reason))
}

fn finish_keyed(
  state: State,
  session: String,
  key: Option(String),
  fingerprint: String,
  outcome: ReceiptOutcome,
) -> State {
  case key {
    None -> state
    Some(value) -> {
      let receipt_key = ReceiptKey(session, value)
      let in_flight = drop_in_flight(state.in_flight, receipt_key)
      let entry = ReceiptEntry(fingerprint:, outcome:)
      let receipts =
        [#(receipt_key, entry), ..drop_receipt(state.receipts, receipt_key)]
        |> list.take(max_receipts)
      State(..state, receipts:, in_flight:)
    }
  }
}

/// Pure release transition for definite pre-send failures: frees both the
/// in-flight lock and the reserved rate-limit timestamp.
pub fn release(
  state: State,
  session: String,
  key: Option(String),
  slot_ms: Int,
) -> State {
  let in_flight = case key {
    Some(value) -> drop_in_flight(state.in_flight, ReceiptKey(session, value))
    None -> state.in_flight
  }
  State(..state, sends: remove_first(state.sends, slot_ms), in_flight:)
}

fn prune_sends(sends: List(Int), now_ms: Int) -> List(Int) {
  let cutoff = now_ms - window_ms
  list.filter(sends, fn(stamp) { stamp > cutoff })
}

fn drop_in_flight(
  items: List(#(ReceiptKey, String)),
  target: ReceiptKey,
) -> List(#(ReceiptKey, String)) {
  list.filter(items, fn(item) { item.0 != target })
}

fn drop_receipt(
  items: List(#(ReceiptKey, ReceiptEntry)),
  target: ReceiptKey,
) -> List(#(ReceiptKey, ReceiptEntry)) {
  list.filter(items, fn(item) { item.0 != target })
}

fn remove_first(items: List(Int), target: Int) -> List(Int) {
  case items {
    [] -> []
    [first, ..rest] if first == target -> rest
    [first, ..rest] -> [first, ..remove_first(rest, target)]
  }
}
