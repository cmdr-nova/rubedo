//// One-shot keyed wakeups. These carry no data and retain no event history.
////
//// The public ETS table `albedo_process_subscriptions` maps each subscription
//// to its notifier process. Each notifier owns its row and monitors the
//// subscribing process. The first subscription that finds no table starts an
//// unlinked owner that creates it and idles for the VM's lifetime. A killed
//// owner takes the table with it: subscriptions waiting then miss the wakes
//// published until the next subscription creates the table again, and wake
//// at their timeouts instead.

import albedo_process
import albedo_process/internal/table
import gleam/bool
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/erlang/reference.{type Reference}
import gleam/list

/// A subscription belongs to the process that creates it. Do not transfer it.
/// Closing it or owner death releases its registry entry and monitor.
pub opaque type Subscription {
  Subscription(
    owner: Pid,
    notifier: Pid,
    monitor: Monitor,
    wakes: Subject(Nil),
    id: Id,
  )
}

type Id =
  #(String, String, Reference)

/// Register before reading the state whose changes `publish` announces.
/// Name a namespace after its owning module. Namespaces and keys are stored
/// as strings and never become atoms.
/// Each call admits one subscription until wait, close, or owner death. There
/// is no global admission cap; callers must bound their concurrent requests.
pub fn subscribe(namespace: String, key: String) -> Subscription {
  let owner = process.self()
  let id = #(namespace, key, reference.new())
  let wakes = process.new_subject()
  let ready = process.new_subject()
  let notifier =
    process.spawn_unlinked(fn() {
      let owner_monitor = process.monitor(owner)
      register(id, process.self())
      process.send(ready, Nil)
      notify(owner_monitor, wakes)
      forget(id)
    })
  let monitor = process.monitor(notifier)
  let started =
    process.new_selector()
    |> process.select_map(ready, fn(_) { Ok(Nil) })
    |> process.select_specific_monitor(monitor, Error)
    |> process.selector_receive_forever
  case started {
    Ok(Nil) -> Subscription(owner, notifier, monitor, wakes, id)
    Error(down) -> {
      // nolint: avoid_panic -- Infallible notifier spawn only fails if the VM or ETS table is gone.
      panic as { "subscription failed: " <> albedo_process.describe_down(down) }
    }
  }
}

/// Wait at most `timeout` milliseconds, then close, including on timeout.
/// Wakeups coalesce. Re-read authoritative state after returning. Only the
/// subscribing process may call this, and timeout must be nonnegative.
pub fn wait(subscription: Subscription, timeout: Int) -> Nil {
  owned(subscription)
  case timeout >= 0 {
    True -> Nil
    False -> {
      // nolint: avoid_panic -- Caller contract violation: negative wait timeout.
      panic as "subscription wait timeout must be nonnegative"
    }
  }
  let _woken = process.receive(subscription.wakes, timeout)
  close(subscription)
}

/// Close without waiting. Returns after the notifier stops and any wake has
/// been removed from the caller's mailbox. Idempotent for its owner.
pub fn close(subscription: Subscription) -> Nil {
  owned(subscription)
  forget(subscription.id)
  // A fresh monitor also makes repeated close calls terminate immediately.
  let closing = process.monitor(subscription.notifier)
  signal(subscription.notifier, Close)
  process.new_selector()
  |> process.select_specific_monitor(closing, fn(_) { Nil })
  |> process.selector_receive_forever
  process.demonitor_process(subscription.monitor)
  // Only the notifier sends wakes. Its exit is ordered after its last wake,
  // so even a publisher racing the timeout cannot leave a stale message.
  let _drained_wake = process.receive(subscription.wakes, 0)
  Nil
}

/// Wake all current subscriptions in this namespace and key, at most once
/// each. Publish after committing state. Later subscribers see no past wake.
pub fn publish(namespace: String, key: String) -> Nil {
  let any = atom.create("_")
  // No table means no subscriber yet, and a table gone since reads as none.
  case table.exists(AlbedoProcessSubscriptions) {
    False -> []
    True ->
      table.unless_missing(
        fn() {
          match_object(AlbedoProcessSubscriptions, #(
            #(namespace, key, any),
            any,
          ))
        },
        [],
      )
  }
  |> list.each(fn(entry) {
    // Taking admits at most one wake even with concurrent publishers.
    case
      table.unless_missing(
        fn() { take(AlbedoProcessSubscriptions, entry.0) },
        [],
      )
    {
      [#(_, notifier)] -> signal(notifier, Wake)
      _ -> Nil
    }
  })
}

/// The process that forwards `subscription`'s wake, for this package's
/// tests.
@internal
pub fn notifier(subscription: Subscription) -> Pid {
  subscription.notifier
}

/// The subject `subscription`'s wake arrives on, for this package's tests.
@internal
pub fn wakes(subscription: Subscription) -> Subject(Nil) {
  subscription.wakes
}

/// Whether the registry still holds `subscription`, for this package's
/// tests.
@internal
pub fn registered(subscription: Subscription) -> Bool {
  table.exists(AlbedoProcessSubscriptions)
  && table.unless_missing(
    fn() { lookup(AlbedoProcessSubscriptions, subscription.id) },
    [],
  )
  != []
}

/// Records `notifier` under `id`, creating the table when there is none.
fn register(id: Id, notifier: Pid) -> Nil {
  table.ensure(AlbedoProcessSubscriptions, fn() {
    ets_new(AlbedoProcessSubscriptions, [
      Public,
      NamedTable,
      ReadConcurrency(True),
    ])
  })
  case
    table.unless_missing(
      fn() { insert(AlbedoProcessSubscriptions, #(id, notifier)) },
      False,
    )
  {
    True -> Nil
    // The table vanished between creating and inserting.
    False -> register(id, notifier)
  }
}

fn forget(id: Id) -> Nil {
  table.unless_missing(
    fn() {
      delete(AlbedoProcessSubscriptions, id)
      Nil
    },
    Nil,
  )
}

/// Forward one wake to the owner, then wait for close or owner death.
fn notify(owner_monitor: Monitor, wakes: Subject(Nil)) -> Nil {
  case receive_signal(owner_monitor) {
    Woken -> {
      process.send(wakes, Nil)
      wait_closed(owner_monitor)
    }
    Closed | OwnerDown -> Nil
  }
}

fn wait_closed(owner_monitor: Monitor) -> Nil {
  case receive_signal(owner_monitor) {
    Closed | OwnerDown -> Nil
    Woken -> wait_closed(owner_monitor)
  }
}

type Event {
  Woken
  Closed
  OwnerDown
}

/// The next wake, close, or owner death. Publishers and the owner send the
/// bare atoms `wake` and `close`.
fn receive_signal(owner_monitor: Monitor) -> Event {
  let received =
    process.new_selector()
    |> process.select_specific_monitor(owner_monitor, fn(_) { Ok(OwnerDown) })
    |> process.select_other(fn(message) {
      case decode.run(message, atom.decoder()) {
        Ok(name) ->
          case atom.to_string(name) {
            "wake" -> Ok(Woken)
            "close" -> Ok(Closed)
            _ -> Error(Nil)
          }
        Error(_) -> Error(Nil)
      }
    })
    |> process.selector_receive_forever
  case received {
    Ok(event) -> event
    Error(Nil) -> receive_signal(owner_monitor)
  }
}

fn owned(subscription: Subscription) -> Nil {
  use <- bool.guard(when: subscription.owner == process.self(), return: Nil)
  // nolint: avoid_panic -- Caller contract violation: subscription used from non-owning process.
  panic as "a subscription belongs to the process that created it"
}

/// The subscription table, the atom `albedo_process_subscriptions`.
type Table {
  AlbedoProcessSubscriptions
}

/// `ets:new` options, as OTP spells them. The table is a `set`, ETS's
/// default.
type TableOption {
  Public
  NamedTable
  ReadConcurrency(Bool)
}

/// A message to a notifier, the atom `wake` or `close`.
type Signal {
  Wake
  Close
}

fn signal(notifier: Pid, message: Signal) -> Nil {
  let _sent = send(notifier, message)
  Nil
}

@external(erlang, "erlang", "send")
fn send(pid: Pid, message: Signal) -> Signal

@external(erlang, "ets", "new")
fn ets_new(name: Table, options: List(TableOption)) -> Table

@external(erlang, "ets", "insert")
fn insert(table: Table, row: #(Id, Pid)) -> Bool

@external(erlang, "ets", "delete")
fn delete(table: Table, id: Id) -> Bool

@external(erlang, "ets", "match_object")
fn match_object(
  table: Table,
  pattern: #(#(String, String, Atom), Atom),
) -> List(#(Id, Pid))

@external(erlang, "ets", "lookup")
fn lookup(table: Table, id: Id) -> List(#(Id, Pid))

@external(erlang, "ets", "take")
fn take(table: Table, id: Id) -> List(#(Id, Pid))
