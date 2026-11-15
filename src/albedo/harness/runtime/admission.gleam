//// Runtime-lifetime reservations made before producer payloads are copied.
////
//// Fixed rows reserve payload storage before forwarding to the runtime. There
//// is no producer payload mailbox here: an atomic replacement of a free ETS
//// row is the admission point. Producers, the runtime, and relays change rows
//// only by compare-and-swap (`select_replace` on the whole previous row), so
//// no lock or extra process hop sits on the admission path. The owner process
//// holds the table, watches requesters, and forwards queued rows. The runtime
//// and this owner die together.
////
//// Every ticket carries a terminal gate, an `atomics` array that survives ETS
//// teardown. Cell 1 records the one terminal outcome (1 delivered, 2 failed).
//// Cell 2 counts the producer and the cleanup intents anchored to it.

import albedo/clock
import albedo/harness/sdk/protect
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/erlang/reference.{type Reference}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set

/// Public requesters per class.
const slots = 64

/// A producer's captured arguments and failure callback must fit this.
const max_bytes = 262_144

/// How often the owner rescans rows without a wake.
const sweep_ms = 10

pub opaque type Pool {
  Pool(wake: Subject(Nil), table: Table)
}

pub opaque type Ticket {
  Ticket(pool: Pool, key: SlotKey, reference: Reference, gate: Gate)
}

pub type Class {
  Preparation
  Observation
  Lifecycle
  Control
}

pub type Refusal {
  Overloaded
  PayloadTooLarge
  OwnerStopped
  InvalidRequest
}

pub type Cleanup {
  Reset
  Forget
}

type Table

type Gate

// Rows of the pool's ETS table, keyed by their second element. Each key type
// below is distinct, so rows of different kinds never collide.

type SlotKey {
  Lane(class: Class, index: Int)
  Owned(id: String, epoch: Epoch, kind: Cleanup)
  NoticeSlot
  RecoverySlot
}

type Epoch {
  Settled
  Admitted(reference: Reference)
}

type Phase {
  Reserved
  Queued
  Forwarded
  Running
  Cancelling
  CancellingNotified
  Terminal
  Retained
  Background
}

type Payload {
  Build(build: fn(Ticket) -> Dynamic)
  Recover(run: fn() -> Nil)
  Cleared
}

type SlotRow {
  Free(key: SlotKey)
  Slot(
    key: SlotKey,
    gate: Gate,
    reference: Reference,
    requester: Pid,
    phase: Phase,
    delivered: Bool,
    failed: Option(fn(String) -> Nil),
    payload: Payload,
    bytes: Int,
    id: Option(String),
    generation: Dynamic,
    since: Int,
    relay: Option(Subject(Nil)),
    order: Int,
    owned: Bool,
    worker: Option(Pid),
    worker_monitor: Option(Monitor),
    anchor: Option(Ticket),
  )
}

type CounterRow {
  Count(name: Counter, value: Int)
}

type Counter {
  RefusedCount
  CancelledCount
  CompletedCount
  MaxPayload
  CleanupRefused
}

type FlagRow {
  Flag(name: FlagName, value: Bool)
}

type FlagName {
  Closing
  WakePending
}

type RuntimeRow {
  RuntimeRow(key: RuntimeKey, runtime: Pid)
}

type RuntimeKey {
  RuntimeKey
}

type EpochRow {
  EpochRow(key: EpochKey, order: Int, preparation: Ticket)
}

type EpochKey {
  EpochKey(id: String)
}

type ResourceRow {
  ResourceRow(key: ResourceKey)
}

type ResourceKey {
  ResourceKey(id: String)
}

type CreditRow {
  FreeCredit(key: CreditKey)
  Credit(key: CreditKey, id: String, generation: Dynamic)
  UnknownCredit(key: CreditKey, id: String, generation: Dynamic)
}

type CreditKey {
  CreditKey(index: Int)
}

/// A match-spec body term, `{const, Row}`.
type Const(row) {
  Const(row)
}

type TableOption {
  Public
  Set
  Keypos(Int)
  WriteConcurrency(Bool)
}

type AtomicsOption {
  Signed(Bool)
}

type UniqueOption {
  Monotonic
  Positive
}

type Owner {
  Owner(
    pool: Pool,
    subject: Subject(Dynamic),
    envelope: fn(Ticket, Dynamic) -> Dynamic,
    cancel: fn(Ticket) -> Dynamic,
    runtime: Monitor,
    watches: Dict(Monitor, Ticket),
    selector: process.Selector(OwnerEvent),
  )
}

type OwnerEvent {
  Woken
  Down(process.Down)
}

pub fn start(
  owner: Subject(a),
  envelope: fn(Ticket, a) -> a,
  cancel: fn(Ticket) -> a,
) -> Pool {
  let ready = process.new_subject()
  process.spawn_unlinked(fn() {
    let table =
      ets_new(atom.create("albedo_runtime_admission"), [
        Public,
        Set,
        Keypos(2),
        WriteConcurrency(True),
      ])
    list.each([Preparation, Observation, Lifecycle, Control], fn(class) {
      int.range(1, slots + 1, Nil, fn(_, index) {
        insert(table, Free(Lane(class, index)))
        Nil
      })
    })
    int.range(1, slots + 1, Nil, fn(_, index) {
      insert(table, FreeCredit(CreditKey(index)))
      Nil
    })
    insert(table, Flag(Closing, False))
    insert(table, Count(CleanupRefused, 0))
    insert(table, Flag(WakePending, False))
    insert(table, Count(RefusedCount, 0))
    insert(table, Count(CancelledCount, 0))
    insert(table, Count(CompletedCount, 0))
    insert(table, Count(MaxPayload, 0))
    let wake = process.new_subject()
    let pool = Pool(wake:, table:)
    process.send(ready, pool)
    let assert Ok(runtime) = process.subject_owner(owner)
    label("albedo_runtime_admission", runtime)
    let monitor = process.monitor(runtime)
    insert(table, RuntimeRow(RuntimeKey, runtime))
    loop(Owner(
      pool:,
      subject: coerce(owner),
      envelope: coerce(envelope),
      cancel: coerce(cancel),
      runtime: monitor,
      watches: dict.new(),
      selector: process.new_selector()
        |> process.select_map(wake, fn(_) { Woken })
        |> process.select_monitors(Down),
    ))
  })
  process.receive_forever(ready)
}

/// The owner forwards `message` only after reserving bounded storage.
pub fn submit(
  pool: Pool,
  class: Class,
  id: String,
  message: fn(Ticket) -> a,
  failed: fn(String) -> Nil,
) -> Result(Ticket, Refusal) {
  let bytes = retained_bytes(#(id, message, failed))
  let table = pool.table
  let outcome =
    alive(fn() {
      case lookup_element(table, Closing, 3) {
        True -> Error(OwnerStopped)
        False if bytes > max_bytes -> {
          update_counter(table, RefusedCount, #(3, 1))
          Error(PayloadTooLarge)
        }
        False -> {
          let gate = new_gate()
          case
            reserve(
              pool,
              class,
              Some(id),
              Build(coerce(message)),
              Some(failed),
              bytes,
              gate,
              1,
            )
          {
            Error(Nil) -> {
              update_counter(table, RefusedCount, #(3, 1))
              Error(Overloaded)
            }
            Ok(accepted) ->
              register_submission(accepted, class, id, bytes, failed)
          }
        }
      }
    })
  case outcome {
    Ok(result) -> result
    Error(Nil) -> Error(OwnerStopped)
  }
}

fn register_submission(
  accepted: Ticket,
  class: Class,
  id: String,
  bytes: Int,
  failed: fn(String) -> Nil,
) -> Result(Ticket, Refusal) {
  let table = accepted.pool.table
  let registered =
    alive(fn() {
      case lookup_element(table, Closing, 3) {
        True -> owner_failed(accepted, failed)
        False -> {
          case lookup(accepted) {
            Ok(Slot(order:, ..)) -> {
              case class {
                Preparation if id != "" ->
                  publish_epoch(table, id, order, accepted)
                _ -> Nil
              }
              activate(accepted)
            }
            _ -> Nil
          }
          update_max(table, MaxPayload, bytes)
          wake(accepted.pool)
        }
      }
    })
  case registered {
    Ok(Nil) -> Nil
    Error(Nil) -> owner_failed(accepted, failed)
  }
  Ok(accepted)
}

/// The terminal gate survives ETS teardown in the producer's ticket. A runtime
/// can die between the slot swap and registration. That remains one accepted
/// owner-death outcome rather than an additional refusal callback.
fn owner_failed(ticket: Ticket, failed: fn(String) -> Nil) -> Nil {
  case claim(ticket, 2) {
    True -> safely(Some(failed), "runtime owner stopped")
    False -> Nil
  }
  release(ticket)
}

fn new_gate() -> Gate {
  let gate = atomics_new(2, [Signed(False)])
  atomics_put(gate, 2, 1)
  gate
}

fn claim(ticket: Ticket, outcome: Int) -> Bool {
  exchanged(compare_exchange(ticket.gate, 1, 0, outcome))
}

/// Takes the row's wrapped id, payload, and failure callback already built,
/// so a scan over a full lane allocates them once rather than per slot.
fn reserve(
  pool: Pool,
  class: Class,
  id: Option(String),
  payload: Payload,
  failed: Option(fn(String) -> Nil),
  bytes: Int,
  gate: Gate,
  index: Int,
) -> Result(Ticket, Nil) {
  case index > slots {
    True -> Error(Nil)
    False -> {
      let key = Lane(class, index)
      let reference = reference.new()
      let row =
        Slot(
          key:,
          gate:,
          reference:,
          requester: process.self(),
          phase: Reserved,
          delivered: False,
          failed:,
          payload:,
          bytes:,
          id:,
          generation: coerce(reference),
          since: clock.monotonic_us(),
          relay: None,
          order: unique_order(),
          owned: False,
          worker: None,
          worker_monitor: None,
          anchor: None,
        )
      case swap(pool.table, Free(key), row) {
        True -> Ok(Ticket(pool:, key:, reference:, gate:))
        False ->
          reserve(pool, class, id, payload, failed, bytes, gate, index + 1)
      }
    }
  }
}

/// Coalesces wakes: only the producer that sets the pending flag sends one.
fn wake(pool: Pool) -> Nil {
  case try_swap(pool.table, Flag(WakePending, False), Flag(WakePending, True)) {
    True -> process.send(pool.wake, Nil)
    False -> Nil
  }
}

fn increment(table: Table, counter: Counter) -> Nil {
  try_increment(table, counter)
}

fn loop(owner: Owner) -> Nil {
  let table = owner.pool.table
  case process.selector_receive(owner.selector, sweep_ms) {
    Ok(Down(down)) if down.monitor == owner.runtime -> finish_owner(owner.pool)
    Ok(Down(down)) -> {
      case dict.get(owner.watches, down.monitor) {
        Ok(ticket) -> cancelled(ticket, "requester stopped", False, owner)
        Error(Nil) -> background_down(owner.pool, down.monitor)
      }
      loop(Owner(..owner, watches: dict.delete(owner.watches, down.monitor)))
    }
    Ok(Woken) -> {
      insert(table, Flag(WakePending, False))
      loop(Owner(..owner, watches: sweep(owner)))
    }
    Error(Nil) -> loop(Owner(..owner, watches: sweep(owner)))
  }
}

fn sweep(owner: Owner) -> Dict(Monitor, Ticket) {
  let ordered =
    rows(owner.pool)
    |> list.sort(fn(left, right) { int.compare(order(left.1), order(right.1)) })
  let live = set.from_list(list.map(ordered, fn(entry) { entry.0 }))
  let retained =
    dict.filter(owner.watches, fn(watch, ticket) {
      case set.contains(live, ticket) {
        True -> True
        False -> {
          process.demonitor_process(watch)
          False
        }
      }
    })
  let watched = set.from_list(dict.values(retained))
  list.fold(ordered, retained, fn(watches, entry) {
    let #(ticket, row) = entry
    case row {
      Free(..) -> watches
      Slot(requester:, phase:, ..) -> {
        let next = case set.contains(watched, ticket) {
          True -> watches
          False -> dict.insert(watches, process.monitor(requester), ticket)
        }
        case process.is_alive(requester) {
          False -> cancelled(ticket, "requester stopped", False, owner)
          True ->
            case phase {
              Background ->
                case lookup(ticket) {
                  Ok(Slot(phase: Background, payload: Recover(run), ..) as full) ->
                    start_background(ticket, full, run)
                  _ -> Nil
                }
              Queued -> forward(ticket, owner)
              Cancelling -> notify_cancel(ticket, owner)
              _ -> Nil
            }
        }
        next
      }
    }
  })
}

fn order(row: SlotRow) -> Int {
  case row {
    Slot(order:, ..) -> order
    Free(..) -> 0
  }
}

/// Repeated scans project metadata in ETS: callbacks and queued payloads are
/// copied only for forwarding or terminal delivery, not on every sweep.
fn rows(pool: Pool) -> List(#(Ticket, SlotRow)) {
  let spec = case persistent_get(AdmissionMetadataSpec, None) {
    Some(spec) -> spec
    None -> {
      let spec = metadata_spec()
      persistent_put(AdmissionMetadataSpec, Some(spec))
      spec
    }
  }
  select(pool.table, spec)
  |> list.map(fn(row) {
    #(
      Ticket(
        pool:,
        key: row.key,
        reference: reference_of(row),
        gate: gate_of(row),
      ),
      row,
    )
  })
}

type MetadataKey {
  AdmissionMetadataSpec
}

/// Selects every slot row with its payload and failure callback blanked. The
/// spec is built once per VM and kept in `persistent_term`.
fn metadata_spec() -> List(#(SlotRow, List(Nil), List(#(SlotRow)))) {
  let head =
    Slot(
      key: variable("$1"),
      gate: variable("$2"),
      reference: variable("$3"),
      requester: variable("$4"),
      phase: variable("$5"),
      delivered: variable("$6"),
      failed: variable("_"),
      payload: variable("_"),
      bytes: variable("$7"),
      id: variable("$8"),
      generation: variable("$9"),
      since: variable("$10"),
      relay: variable("$11"),
      order: variable("$12"),
      owned: variable("$13"),
      worker: variable("$14"),
      worker_monitor: variable("$15"),
      anchor: variable("_"),
    )
  let projection = Slot(..head, failed: None, payload: Cleared, anchor: None)
  [#(head, [], [#(projection)])]
}

fn reference_of(row: SlotRow) -> Reference {
  case row {
    Slot(reference:, ..) -> reference
    Free(..) -> panic as "a free admission row has no reference"
  }
}

fn gate_of(row: SlotRow) -> Gate {
  case row {
    Slot(gate:, ..) -> gate
    Free(..) -> panic as "a free admission row has no gate"
  }
}

fn forward(ticket: Ticket, owner: Owner) -> Nil {
  case lookup(ticket) {
    Ok(Slot(phase: Queued, payload: Build(build), ..) as row) ->
      case
        replace(ticket, row, Slot(..row, phase: Forwarded, payload: Cleared))
      {
        True ->
          process.send(owner.subject, owner.envelope(ticket, build(ticket)))
        False -> Nil
      }
    _ -> Nil
  }
}

fn notify_cancel(ticket: Ticket, owner: Owner) -> Nil {
  case lookup(ticket) {
    Ok(Slot(phase: Cancelling, ..) as row) ->
      case replace(ticket, row, Slot(..row, phase: CancellingNotified)) {
        True -> process.send(owner.subject, owner.cancel(ticket))
        False -> Nil
      }
    _ -> Nil
  }
}

fn lookup(ticket: Ticket) -> Result(SlotRow, Nil) {
  case try_lookup(ticket.pool.table, ticket.key) {
    [Slot(reference:, gate:, ..) as row]
      if reference == ticket.reference && gate == ticket.gate
    -> Ok(row)
    _ -> Error(Nil)
  }
}

fn replace(ticket: Ticket, old: SlotRow, new: SlotRow) -> Bool {
  try_swap(ticket.pool.table, old, new)
}

pub fn live(ticket: Ticket) -> Bool {
  case lookup(ticket) {
    Ok(Slot(delivered: False, ..)) -> True
    _ -> False
  }
}

/// Success/failure and cancellation race for one delivery. Cancelled active
/// requests retain their reservation until the runtime finishes or withdraws it.
pub fn complete(ticket: Ticket, deliver: fn() -> Nil) -> Nil {
  case lookup(ticket) {
    Ok(Slot(delivered: False, ..) as row) ->
      case replace(ticket, row, Slot(..row, delivered: True, phase: Terminal)) {
        True ->
          finally(
            fn() {
              case claim(ticket, 1) {
                True -> deliver()
                False -> Nil
              }
            },
            fn() { release(ticket) },
          )
        False -> complete(ticket, deliver)
      }
    Ok(Slot(delivered: True, ..)) -> release(ticket)
    _ -> Nil
  }
}

pub fn cancel(ticket: Ticket) -> Nil {
  fail(ticket, "runtime request cancelled", True)
  Nil
}

fn fail(ticket: Ticket, reason: String, deliver: Bool) -> Bool {
  case lookup(ticket) {
    Ok(Slot(delivered: False, failed:, ..) as row) ->
      case
        replace(
          ticket,
          row,
          Slot(..row, delivered: True, phase: Cancelling, payload: Cleared),
        )
      {
        True -> {
          increment(ticket.pool.table, CancelledCount)
          case claim(ticket, 2) && deliver {
            True -> safely(failed, reason)
            False -> Nil
          }
          wake(ticket.pool)
          True
        }
        False -> fail(ticket, reason, deliver)
      }
    _ -> False
  }
}

fn cancelled(
  ticket: Ticket,
  reason: String,
  deliver: Bool,
  owner: Owner,
) -> Nil {
  fail(ticket, reason, deliver)
  notify_cancel(ticket, owner)
}

/// A cleanup intent holds its preparation's slot even after the requester
/// withdraws. Gate cell 2 counts the producer and dependent cleanup intents.
/// A zero count cannot be acquired again, so cleanup racing release either
/// retains the original slot or joins the resource's coalesced settled intent.
fn acquire_anchor(ticket: Ticket) -> Option(Ticket) {
  case atomics_get(ticket.gate, 2) {
    0 -> None
    count ->
      case exchanged(compare_exchange(ticket.gate, 2, count, count + 1)) {
        True -> Some(ticket)
        False -> acquire_anchor(ticket)
      }
  }
}

fn release_anchor(anchor: Option(Ticket)) -> Nil {
  case anchor {
    None -> Nil
    Some(ticket) ->
      case atomics_sub_get(ticket.gate, 2, 1) {
        0 -> release(ticket)
        _ -> Nil
      }
  }
}

/// Every table operation here tolerates the owner's teardown, so a release
/// racing runtime exit returns quietly.
pub fn release(ticket: Ticket) -> Nil {
  let table = ticket.pool.table
  case lookup(ticket) {
    Ok(Slot(owned: True, relay:, anchor:, ..) as row) ->
      case try_delete(table, row) {
        True -> {
          finish_release(table, relay)
          release_anchor(anchor)
        }
        False -> release(ticket)
      }
    Ok(Slot(phase: Retained, relay:, ..) as row) ->
      case atomics_get(ticket.gate, 2) {
        0 ->
          case replace(ticket, row, Free(ticket.key)) {
            True -> finish_release(table, relay)
            False -> release(ticket)
          }
        _ -> Nil
      }
    Ok(Slot(..) as row) ->
      case
        replace(
          ticket,
          row,
          Slot(
            ..row,
            phase: Retained,
            delivered: True,
            payload: Cleared,
            failed: None,
          ),
        )
      {
        True -> release_anchor(Some(ticket))
        False -> release(ticket)
      }
    _ -> Nil
  }
}

fn finish_release(table: Table, relay: Option(Subject(Nil))) -> Nil {
  case relay {
    Some(relay) -> process.send(relay, Nil)
    None -> Nil
  }
  increment(table, CompletedCount)
}

pub fn bind(ticket: Ticket, id: String, generation: a) -> Nil {
  case lookup(ticket) {
    Ok(Slot(..) as row) ->
      case
        replace(
          ticket,
          row,
          Slot(..row, id: Some(id), generation: coerce(generation)),
        )
      {
        True -> Nil
        False -> bind(ticket, id, generation)
      }
    _ -> Nil
  }
}

fn safely(failed: Option(fn(String) -> Nil), reason: String) -> Nil {
  case failed {
    None -> Nil
    Some(failed) ->
      case protect.attempt(fn() { failed(reason) }) {
        Ok(Nil) -> Nil
        Error(crash) -> {
          logger_error("admission callback ~ts", [crash])
          Nil
        }
      }
  }
}

pub fn snapshot(pool: Pool) -> String {
  stats(pool)
  |> dict.to_list
  |> list.map(fn(entry) { #(entry.0, json.int(entry.1)) })
  |> json.object
  |> json.to_string
}

/// Reservation, credit, and refusal counts with the owner's mailbox and
/// memory, for snapshots and measurement.
pub fn stats(pool: Pool) -> Dict(String, Int) {
  let table = pool.table
  let owner = owner(pool)
  let current =
    list.filter_map(rows(pool), fn(entry) {
      case entry.1 {
        Slot(..) as row -> Ok(row)
        Free(..) -> Error(Nil)
      }
    })
  let now = clock.monotonic_us()
  let count = fn(keep: fn(SlotRow) -> Bool) {
    list.length(list.filter(current, keep))
  }
  let phase_in = fn(phases: List(Phase)) {
    count(fn(row) {
      case row {
        Slot(phase:, ..) -> list.contains(phases, phase)
        Free(..) -> False
      }
    })
  }
  let owned = fn(row: SlotRow) {
    case row {
      Slot(owned:, ..) -> owned
      Free(..) -> False
    }
  }
  let credits =
    list.length(match_object(table, Credit(wildcard(), wildcard(), wildcard())))
  let unknown =
    list.length(match_object(
      table,
      UnknownCredit(wildcard(), wildcard(), wildcard()),
    ))
  dict.from_list([
    #("reserved", list.length(current)),
    #("public_reserved", count(fn(row) { !owned(row) })),
    #("cleanup_anchors", phase_in([Retained])),
    #("owned_reserved", count(owned)),
    #("pool_mailbox", info(owner, "message_queue_len")),
    #("pool_bytes", info(owner, "memory")),
    #(
      "table_bytes",
      ets_info(table, atom.create("memory"))
        * word_size(atom.create("wordsize")),
    ),
    #("max_payload_bytes", lookup_element(table, MaxPayload, 3)),
    #("cleanup_credits", credits + unknown),
    #("unconfirmed_credits", unknown),
    #("cleanup_refused", lookup_element(table, CleanupRefused, 3)),
    #("queued", phase_in([Queued, Forwarded])),
    #("running", phase_in([Running])),
    #("cancelling", phase_in([Cancelling, CancellingNotified])),
    #(
      "retained_bytes",
      int.sum(
        list.map(current, fn(row) {
          case row {
            Slot(bytes:, ..) -> bytes
            Free(..) -> 0
          }
        }),
      ),
    ),
    #(
      "oldest_us",
      list.fold(current, 0, fn(oldest, row) {
        case row {
          Slot(since:, ..) -> int.max(oldest, now - since)
          Free(..) -> oldest
        }
      }),
    ),
    #("refused", lookup_element(table, RefusedCount, 3)),
    #("cancelled", lookup_element(table, CancelledCount, 3)),
    #("completed", lookup_element(table, CompletedCount, 3)),
  ])
}

/// An anchor reserves storage, but its producer already settled. Do not replay
/// or withdraw that completed request while dependent cleanup holds the slot.
pub fn retained(ticket: Ticket) -> Bool {
  case lookup(ticket) {
    Ok(Slot(phase: Retained, ..)) -> False
    Ok(_) -> True
    Error(Nil) -> False
  }
}

/// A finite, alias-backed wait. Timeout withdraws the requester.
///
/// One relay per reserved synchronous requester, never before reservation.
/// It watches requester and runtime, so timeout or death cannot strand it.
pub fn call(
  pool: Pool,
  class: Class,
  id: String,
  message: fn(Subject(a)) -> b,
  timeout: Int,
  failed: fn(String) -> a,
) -> a {
  use reply, monitor <- with_reply(owner(pool))
  let requester = process.self()
  let send = fn(value) { process.send(reply, Ok(value)) }
  let build = fn(ticket) {
    subject_message(pool, requester, ticket, message, send, None)
  }
  case
    submit(pool, class, id, build, fn(reason) {
      process.send(reply, Error(reason))
    })
  {
    Error(refusal) -> failed(refusal_text(refusal))
    Ok(ticket) -> {
      let answer =
        process.new_selector()
        |> process.select(reply)
        |> process.select_specific_monitor(monitor, fn(_) {
          Error("runtime admission owner stopped")
        })
        |> process.selector_receive(timeout)
      case answer {
        Ok(Ok(value)) -> value
        Ok(Error(reason)) -> failed(reason)
        Error(Nil) -> {
          fail(ticket, "runtime request timed out", True)
          case
            process.new_selector()
            |> process.select(reply)
            |> process.selector_receive(0)
          {
            Ok(Ok(value)) -> value
            Ok(Error(reason)) -> failed(reason)
            Error(Nil) -> failed("runtime request timed out")
          }
        }
      }
    }
  }
}

fn set_relay(ticket: Ticket, relay: Subject(Nil)) -> Nil {
  case lookup(ticket) {
    Ok(Slot(delivered: True, ..)) -> process.send(relay, Nil)
    Ok(Slot(..) as row) ->
      case replace(ticket, row, Slot(..row, relay: Some(relay))) {
        True -> Nil
        False -> set_relay(ticket, relay)
      }
    _ -> process.send(relay, Nil)
  }
}

fn refusal_text(refusal: Refusal) -> String {
  case refusal {
    Overloaded -> "runtime admission is full"
    PayloadTooLarge -> "runtime request exceeds the admission payload budget"
    OwnerStopped | InvalidRequest -> "runtime owner is unavailable"
  }
}

type Relay(a) {
  Relay(
    ticket: Ticket,
    send: fn(a) -> Nil,
    inbox: Subject(a),
    cancel: Subject(Nil),
    requester: Option(Monitor),
    pool: Monitor,
    runtime: Monitor,
  )
}

type RelayEvent(a) {
  Answered(a)
  RelayCancelled
  RequesterDown
  PoolDown
  RuntimeDown
}

fn relay_wait(relay: Relay(a), deadline: Option(Int)) -> Nil {
  let selector =
    process.new_selector()
    |> process.select_map(relay.inbox, Answered)
    |> process.select_map(relay.cancel, fn(_) { RelayCancelled })
    |> process.select_specific_monitor(relay.pool, fn(_) { PoolDown })
    |> process.select_specific_monitor(relay.runtime, fn(_) { RuntimeDown })
  let selector = case relay.requester {
    Some(watch) ->
      process.select_specific_monitor(selector, watch, fn(_) { RequesterDown })
    None -> selector
  }
  let event = case deadline {
    None -> Ok(process.selector_receive_forever(selector))
    Some(deadline) ->
      process.selector_receive(
        selector,
        int.max(0, deadline - clock.monotonic_ms()),
      )
  }
  let ticket = relay.ticket
  case event {
    Ok(Answered(value)) -> complete(ticket, fn() { relay.send(value) })
    Ok(RequesterDown) -> {
      fail(ticket, "requester stopped", False)
      relay_wait(Relay(..relay, requester: None), None)
    }
    Ok(RuntimeDown) -> {
      fail(ticket, "runtime owner stopped", True)
      release(ticket)
    }
    Ok(PoolDown) | Ok(RelayCancelled) -> Nil
    Error(Nil) -> {
      fail(ticket, "runtime request timed out", True)
      relay_wait(relay, None)
    }
  }
}

/// Required cleanup is reserved against a resource's last admitted epoch,
/// separately from public waiter capacity. Equivalent requests coalesce only
/// until another preparation request for that session is admitted.
pub fn required(
  pool: Pool,
  id: String,
  kind: Cleanup,
  message: fn() -> a,
) -> Nil {
  let table = pool.table
  let _ =
    alive(fn() {
      case lookup_rows(table, EpochKey(id)) {
        [EpochRow(preparation:, ..)] -> {
          let anchor = acquire_anchor(preparation)
          case anchor != None || member(table, ResourceKey(id)) {
            False -> Nil
            True -> {
              let #(epoch, generation) = case anchor {
                None -> #(Settled, coerce(Settled))
                Some(anchor) -> #(
                  Admitted(anchor.reference),
                  coerce(anchor.reference),
                )
              }
              let row =
                Slot(
                  key: Owned(id, epoch, kind),
                  gate: new_gate(),
                  reference: reference.new(),
                  requester: owner(pool),
                  phase: Queued,
                  delivered: False,
                  failed: Some(ignore_failure),
                  payload: Build(fn(_) { coerce(message()) }),
                  bytes: retained_bytes(message),
                  id: Some(id),
                  generation:,
                  since: clock.monotonic_us(),
                  relay: None,
                  order: unique_order(),
                  owned: True,
                  worker: None,
                  worker_monitor: None,
                  anchor:,
                )
              case insert_new(table, row) {
                True -> wake(pool)
                False -> release_anchor(anchor)
              }
            }
          }
        }
        _ -> Nil
      }
    })
  Nil
}

fn ignore_failure(_reason: String) -> Nil {
  Nil
}

/// Epoch records exist only for retained resources or admitted work. A producer
/// reservation races this scan safely: a present row keeps its epoch alive.
pub fn retain_resources(pool: Pool, ids: List(String)) -> Nil {
  let table = pool.table
  let retained = set.from_list(ids)
  list.each(match_object(table, ResourceRow(wildcard())), fn(row) {
    case set.contains(retained, row.key.id) {
      True -> Nil
      False -> {
        delete_object(table, row)
        Nil
      }
    }
  })
  list.each(
    match_object(table, EpochRow(wildcard(), wildcard(), wildcard())),
    fn(row) { prune_epoch(pool, row) },
  )
}

fn prune_epoch(pool: Pool, row: EpochRow) -> Nil {
  let id = row.key.id
  let admitted =
    list.any(rows(pool), fn(entry) {
      case entry.1 {
        Slot(id: Some(row_id), ..) -> row_id == id
        _ -> False
      }
    })
  case member(pool.table, ResourceKey(id)) || admitted {
    True -> Nil
    False -> {
      delete_object(pool.table, row)
      Nil
    }
  }
}

pub fn own(pool: Pool, id: String) -> Nil {
  insert(pool.table, ResourceRow(ResourceKey(id)))
  Nil
}

pub fn owner(pool: Pool) -> Pid {
  let assert Ok(owner) = process.subject_owner(pool.wake)
  owner
}

pub fn notice(pool: Pool, message: fn() -> a) -> Nil {
  let _ =
    alive(fn() {
      let row =
        Slot(
          key: NoticeSlot,
          gate: new_gate(),
          reference: reference.new(),
          requester: owner(pool),
          phase: Queued,
          delivered: False,
          failed: Some(ignore_failure),
          payload: Build(fn(_) { coerce(message()) }),
          bytes: retained_bytes(message),
          id: None,
          generation: undefined(),
          since: clock.monotonic_us(),
          relay: None,
          order: unique_order(),
          owned: True,
          worker: None,
          worker_monitor: None,
          anchor: None,
        )
      insert_new(pool.table, row)
      wake(pool)
    })
  Nil
}

pub fn running(pool: Pool, id: String, generation: a) -> Nil {
  let generation: Dynamic = coerce(generation)
  list.each(rows(pool), fn(entry) {
    case entry.1 {
      Slot(id: Some(row_id), generation: row_generation, ..)
        if row_id == id && row_generation == generation
      -> running_ticket(entry.0)
      _ -> Nil
    }
  })
}

pub fn running_ticket(ticket: Ticket) -> Nil {
  case lookup(ticket) {
    Ok(Slot(phase: Forwarded, ..) as row) ->
      case replace(ticket, row, Slot(..row, phase: Running)) {
        True -> Nil
        False -> running_ticket(ticket)
      }
    _ -> Nil
  }
}

fn subject_message(
  pool: Pool,
  requester: Pid,
  ticket: Ticket,
  message: fn(Subject(a)) -> b,
  send: fn(a) -> Nil,
  deadline: Option(Int),
) -> b {
  let ready = process.new_subject()
  process.spawn_unlinked(fn() {
    let watch = process.monitor(requester)
    let pool_watch = process.monitor(owner(pool))
    let runtime = lookup_element(pool.table, RuntimeKey, 3)
    label("albedo_runtime_reply", runtime)
    let runtime_watch = process.monitor(runtime)
    let inbox = process.new_subject()
    let cancel = process.new_subject()
    process.send(ready, #(inbox, cancel))
    relay_wait(
      Relay(
        ticket:,
        send:,
        inbox:,
        cancel:,
        requester: Some(watch),
        pool: pool_watch,
        runtime: runtime_watch,
      ),
      deadline,
    )
  })
  let #(inbox, cancel) = process.receive_forever(ready)
  set_relay(ticket, cancel)
  message(inbox)
}

pub fn submit_subject(
  pool: Pool,
  class: Class,
  id: String,
  message: fn(Subject(a)) -> b,
  timeout: Int,
  answer: fn(a) -> Nil,
  failed: fn(String) -> Nil,
) -> Result(Ticket, Refusal) {
  let requester = process.self()
  let deadline = clock.monotonic_ms() + timeout
  submit(
    pool,
    class,
    id,
    fn(ticket) {
      subject_message(pool, requester, ticket, message, answer, Some(deadline))
    },
    failed,
  )
}

fn activate(ticket: Ticket) -> Nil {
  case lookup(ticket) {
    Ok(Slot(phase: Reserved, ..) as row) ->
      case replace(ticket, row, Slot(..row, phase: Queued)) {
        True -> Nil
        False -> activate(ticket)
      }
    _ -> Nil
  }
}

fn publish_epoch(table: Table, id: String, order: Int, ticket: Ticket) -> Nil {
  let row = EpochRow(EpochKey(id), order, ticket)
  case insert_new(table, row) {
    True -> Nil
    False ->
      case lookup_rows(table, EpochKey(id)) {
        [EpochRow(order: earlier, ..) as previous] if earlier < order ->
          case swap(table, previous, row) {
            True -> Nil
            False -> publish_epoch(table, id, order, ticket)
          }
        [_, ..] -> Nil
        [] -> publish_epoch(table, id, order, ticket)
      }
  }
}

fn update_max(table: Table, counter: Counter, value: Int) -> Nil {
  let previous = lookup_element(table, counter, 3)
  case value > previous {
    False -> Nil
    True ->
      case swap(table, Count(counter, previous), Count(counter, value)) {
        True -> Nil
        False -> update_max(table, counter, value)
      }
  }
}

/// Replies sent by the runtime precede its DOWN signal to each relay. Let the
/// relay choose that ordering while keeping ETS alive. Failing it here would
/// race an already-sent successful shutdown reply.
fn finish_owner(pool: Pool) -> Nil {
  insert(pool.table, Flag(Closing, True))
  let relays =
    list.fold(rows(pool), dict.new(), fn(relays, entry) {
      let #(ticket, row) = entry
      case row {
        Free(..) -> relays
        Slot(worker:, relay:, ..) -> {
          case worker {
            Some(worker) -> process.kill(worker)
            None -> Nil
          }
          case relay {
            None -> {
              fail(ticket, "runtime owner stopped", True)
              relays
            }
            Some(relay) -> {
              let assert Ok(pid) = process.subject_owner(relay)
              dict.insert(relays, process.monitor(pid), ticket)
            }
          }
        }
      }
    })
  drain_relays(
    relays,
    process.new_selector() |> process.select_monitors(fn(down) { down.monitor }),
  )
}

fn drain_relays(
  relays: Dict(Monitor, Ticket),
  selector: process.Selector(Monitor),
) -> Nil {
  case dict.is_empty(relays) {
    True -> Nil
    False -> {
      let watch = process.selector_receive_forever(selector)
      case dict.get(relays, watch) {
        Ok(ticket) -> {
          fail(ticket, "runtime reply relay stopped", True)
          release(ticket)
          drain_relays(dict.delete(relays, watch), selector)
        }
        Error(Nil) -> drain_relays(relays, selector)
      }
    }
  }
}

/// A finite cleanup credit precedes allocation and remains until publication
/// transfers ownership, or retirement confirms termination.
pub fn reserve_generation(pool: Pool, id: String, generation: a) -> Bool {
  let table = pool.table
  let generation: Dynamic = coerce(generation)
  case
    match_object(table, Credit(wildcard(), wildcard(), generation)) != []
    || match_object(table, UnknownCredit(wildcard(), wildcard(), generation))
    != []
  {
    True -> True
    False -> take_credit(table, id, generation, 1)
  }
}

fn take_credit(
  table: Table,
  id: String,
  generation: Dynamic,
  index: Int,
) -> Bool {
  case index > slots {
    True -> {
      update_counter(table, CleanupRefused, #(3, 1))
      False
    }
    False -> {
      let key = CreditKey(index)
      case swap(table, FreeCredit(key), Credit(key, id, generation)) {
        True -> True
        False -> take_credit(table, id, generation, index + 1)
      }
    }
  }
}

pub fn release_generation(pool: Pool, generation: a) -> Nil {
  let table = pool.table
  list.each(
    match_object(table, Credit(wildcard(), wildcard(), coerce(generation))),
    fn(row) {
      swap(table, row, FreeCredit(row.key))
      Nil
    },
  )
}

/// Recovery has one runtime-lifetime producer, reserved before spawning. Its
/// per-record reattach calls still use ordinary requester/worker admission.
pub fn background(pool: Pool, run: fn() -> Nil) -> Result(Ticket, Refusal) {
  let outcome =
    alive(fn() {
      let bytes = retained_bytes(run)
      case bytes > max_bytes {
        True -> Error(PayloadTooLarge)
        False -> {
          let reference = reference.new()
          let gate = new_gate()
          let row =
            Slot(
              key: RecoverySlot,
              gate:,
              reference:,
              requester: owner(pool),
              phase: Background,
              delivered: False,
              failed: Some(ignore_failure),
              payload: Recover(run),
              bytes:,
              id: None,
              generation: undefined(),
              since: clock.monotonic_us(),
              relay: None,
              order: unique_order(),
              owned: True,
              worker: None,
              worker_monitor: None,
              anchor: None,
            )
          case insert_new(pool.table, row) {
            True -> {
              wake(pool)
              Ok(Ticket(pool:, key: RecoverySlot, reference:, gate:))
            }
            False ->
              case recovery_ticket(pool) {
                Ok(existing) -> Ok(existing)
                Error(Nil) -> background(pool, run)
              }
          }
        }
      }
    })
  case outcome {
    Ok(result) -> result
    Error(Nil) -> Error(OwnerStopped)
  }
}

fn recovery_ticket(pool: Pool) -> Result(Ticket, Nil) {
  case lookup_rows(pool.table, RecoverySlot) {
    [Slot(reference:, gate:, ..)] ->
      Ok(Ticket(pool:, key: RecoverySlot, reference:, gate:))
    _ -> Error(Nil)
  }
}

/// The worker waits for its start signal until its monitor is recorded in the
/// row, so a lost swap can kill it before it runs.
fn start_background(ticket: Ticket, row: SlotRow, run: fn() -> Nil) -> Nil {
  let tag = coerce(reference.new())
  let worker =
    process.spawn_unlinked(fn() {
      process.receive_forever(process.unsafely_create_subject(
        process.self(),
        tag,
      ))
      finally(run, fn() { complete(ticket, fn() { Nil }) })
    })
  let monitor = process.monitor(worker)
  let running = case row {
    Slot(..) ->
      Slot(
        ..row,
        phase: Running,
        payload: Cleared,
        worker: Some(worker),
        worker_monitor: Some(monitor),
      )
    Free(..) -> row
  }
  case replace(ticket, row, running) {
    True -> process.send(process.unsafely_create_subject(worker, tag), Nil)
    False -> process.kill(worker)
  }
}

fn background_down(pool: Pool, watch: Monitor) -> Nil {
  list.each(rows(pool), fn(entry) {
    case entry.1 {
      Slot(worker_monitor: Some(monitor), ..) if monitor == watch -> {
        fail(entry.0, "runtime recovery producer stopped", True)
        release(entry.0)
      }
      _ -> Nil
    }
  })
}

/// No result names resources allocated before a preparation worker died.
/// Keep that finite credit unknown until runtime exit rather than inventing
/// proof that every extension's external cleanup has completed.
pub fn unknown_generation(pool: Pool, generation: a) -> Nil {
  let table = pool.table
  list.each(
    match_object(table, Credit(wildcard(), wildcard(), coerce(generation))),
    fn(row) {
      case row {
        Credit(key:, id:, generation:) -> {
          swap(table, row, UnknownCredit(key, id, generation))
          Nil
        }
        _ -> Nil
      }
    },
  )
}

fn exchanged(result: Dynamic) -> Bool {
  result == atom.to_dynamic(atom.create("ok"))
}

fn info(pid: Pid, item: String) -> Int {
  case
    decode.run(process_info(pid, atom.create(item)), decode.at([1], decode.int))
  {
    Ok(value) -> value
    Error(_) -> 0
  }
}

fn unique_order() -> Int {
  unique_integer([Monotonic, Positive])
}

/// A match-spec variable or wildcard, placed in a typed row pattern.
fn variable(name: String) -> a {
  coerce(atom.create(name))
}

fn wildcard() -> a {
  variable("_")
}

fn undefined() -> Dynamic {
  atom.to_dynamic(atom.create("undefined"))
}

/// Replaces exactly `old` with `new`. Fails when another writer changed it.
fn swap(table: Table, old: row, new: row) -> Bool {
  select_replace(table, [#(old, [], [Const(new)])]) == 1
}

@external(erlang, "albedo_runtime_admission", "lookup")
fn try_lookup(table: Table, key: key) -> List(row)

@external(erlang, "albedo_runtime_admission", "swap")
fn try_swap(table: Table, old: row, new: row) -> Bool

@external(erlang, "persistent_term", "get")
fn persistent_get(key: key, default: Option(value)) -> Option(value)

@external(erlang, "persistent_term", "put")
fn persistent_put(key: key, value: Option(value)) -> Nil

@external(erlang, "albedo_runtime_admission", "delete")
fn try_delete(table: Table, row: row) -> Bool

@external(erlang, "albedo_runtime_admission", "increment")
fn try_increment(table: Table, counter: Counter) -> Nil

@external(erlang, "albedo_runtime_admission", "alive")
fn alive(run: fn() -> a) -> Result(a, Nil)

@external(erlang, "albedo_runtime_admission", "finally")
fn finally(run: fn() -> a, after: fn() -> b) -> a

@external(erlang, "albedo_runtime_admission", "retained_bytes")
fn retained_bytes(term: a) -> Int

@external(erlang, "albedo_actor_call", "with_reply")
fn with_reply(
  callee: Pid,
  run: fn(Subject(Result(a, String)), Monitor) -> b,
) -> b

@external(erlang, "albedo_process", "label")
fn label(kind: String, id: Pid) -> Nil

@external(erlang, "logger", "error")
fn logger_error(format: String, arguments: List(String)) -> Dynamic

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b

@external(erlang, "erlang", "unique_integer")
fn unique_integer(options: List(UniqueOption)) -> Int

@external(erlang, "erlang", "process_info")
fn process_info(pid: Pid, item: Atom) -> Dynamic

@external(erlang, "erlang", "system_info")
fn word_size(item: Atom) -> Int

@external(erlang, "ets", "new")
fn ets_new(name: Atom, options: List(TableOption)) -> Table

@external(erlang, "ets", "info")
fn ets_info(table: Table, item: Atom) -> Int

@external(erlang, "ets", "insert")
fn insert(table: Table, row: row) -> Bool

@external(erlang, "ets", "insert_new")
fn insert_new(table: Table, row: row) -> Bool

@external(erlang, "ets", "lookup")
fn lookup_rows(table: Table, key: key) -> List(row)

@external(erlang, "ets", "lookup_element")
fn lookup_element(table: Table, key: key, position: Int) -> value

@external(erlang, "ets", "member")
fn member(table: Table, key: key) -> Bool

@external(erlang, "ets", "match_object")
fn match_object(table: Table, pattern: row) -> List(row)

@external(erlang, "ets", "delete_object")
fn delete_object(table: Table, row: row) -> Bool

@external(erlang, "ets", "select")
fn select(
  table: Table,
  spec: List(#(SlotRow, List(Nil), List(#(SlotRow)))),
) -> List(SlotRow)

@external(erlang, "ets", "select_replace")
fn select_replace(
  table: Table,
  spec: List(#(row, List(Nil), List(Const(row)))),
) -> Int

@external(erlang, "ets", "update_counter")
fn update_counter(table: Table, counter: Counter, operation: #(Int, Int)) -> Int

@external(erlang, "atomics", "new")
fn atomics_new(size: Int, options: List(AtomicsOption)) -> Gate

@external(erlang, "atomics", "put")
fn atomics_put(gate: Gate, index: Int, value: Int) -> Dynamic

@external(erlang, "atomics", "get")
fn atomics_get(gate: Gate, index: Int) -> Int

@external(erlang, "atomics", "sub_get")
fn atomics_sub_get(gate: Gate, index: Int, value: Int) -> Int

@external(erlang, "atomics", "compare_exchange")
fn compare_exchange(
  gate: Gate,
  index: Int,
  expected: Int,
  desired: Int,
) -> Dynamic
