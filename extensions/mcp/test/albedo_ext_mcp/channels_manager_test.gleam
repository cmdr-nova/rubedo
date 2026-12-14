//// The daemon-owned channel listeners: one worker per subscribed (session,
//// server) pair holds a persistent client and posts what the server pushes.
//// These drive the manager against a stdio fake that pushes exactly the
//// frames a test names, while the settings, the stored pairs, and the inbox
//// posting are seams.

import albedo_clock
import albedo_ext_mcp/channel_support
import albedo_ext_mcp/channels_config.{Config, Server}
import albedo_ext_mcp/channels_ledger
import albedo_ext_mcp/channels_manager.{
  type Pair, Ended, Listening, Opened, Suspended, Unusable,
}
import albedo_ext_mcp/client
import albedo_process/pinned
import albedo_protect
import albedo_sdk/network_context
import gleam/dynamic
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleeunit/should

/// The facts the seams answer from. They live in `pinned`, so a test changes
/// them while the manager and its workers run.
type Facts {
  Facts(
    /// The fingerprints of the configured channel servers, by name.
    servers: List(#(String, String)),
    /// The stored subscriptions.
    pairs: List(Pair),
    /// Whether the fake declares the channel capability when it opens.
    declared: Bool,
    suspended: List(String),
    ended: List(String),
  )
}

fn store() -> pinned.Pinned(Facts) {
  pinned.new("albedo_ext_mcp/channels_manager_test")
}

fn save(key: String, facts: Facts) -> Nil {
  pinned.put(store(), key, facts)
}

fn facts(key: String) -> Facts {
  pinned.get(store(), key) |> result.unwrap(Facts([], [], False, [], []))
}

/// What a test hears from the seams.
type Heard {
  /// A worker opened the fake and owns this client.
  Open(client.Client)
  /// The settings were read.
  ConfigRead
  /// A worker posted this body for this pair with this quiet window, from
  /// this process.
  Post(Pair, String, Int, process.Pid)
  Report(Pair, channels_ledger.Status, Option(String))
  EndSession(String)
}

fn seams(key: String, heard: Subject(Heard)) -> channels_manager.Seams {
  channels_manager.Seams(
    config: fn() {
      process.send(heard, ConfigRead)
      let servers =
        list.map(facts(key).servers, fn(entry) {
          Server(entry.0, dynamic.nil(), dynamic.nil(), entry.1)
        })
      Ok(Config(servers, 1500, []))
    },
    pairs: fn() { Ok(facts(key).pairs) },
    standing: fn(session) { session_standing(key, session) },
    end_session: fn(session) { process.send(heard, EndSession(session)) },
    // What production's `open` does, against the fake: the worker owns the
    // client, and the test hears of it so it can ask the server to push.
    open: fn(_, _) { open_channel(key, heard) },
    post: fn(pair, body, debounce_ms) {
      process.send(heard, Post(pair, body, debounce_ms, process.self()))
      Ok(True)
    },
    report: fn(pair, status, detail) {
      process.send(heard, Report(pair, status, detail))
    },
  )
}

fn session_standing(key: String, session: String) -> channels_manager.Standing {
  let facts = facts(key)
  case
    list.contains(facts.ended, session),
    list.contains(facts.suspended, session)
  {
    True, _ -> Ended
    False, True -> Suspended
    False, False -> Listening
  }
}

fn open_channel(
  key: String,
  heard: Subject(Heard),
) -> Result(channels_manager.Opened, channels_manager.Refusal) {
  let declared = facts(key).declared
  let assert Ok(connection) =
    client.start(
      channel_support.transport("modern", declared),
      channel_support.wait_ms,
      process.self(),
    )
  process.send(heard, Open(connection))
  case declared {
    False -> {
      client.close(connection)
      Error(Unusable("no channel"))
    }
    True ->
      Ok(
        Opened(
          pid: client.pid(connection),
          listen: client.on_channel(connection, _),
          close: fn() { client.close(connection) },
        ),
      )
  }
}

/// The next thing heard that `pick` takes, skipping what it does not.
fn next(heard: Subject(Heard), pick: fn(Heard) -> Result(a, Nil)) -> a {
  let assert Ok(message) = process.receive(heard, channel_support.wait_ms)
    as "the manager went quiet"
  case pick(message) {
    Ok(found) -> found
    Error(Nil) -> next(heard, pick)
  }
}

fn opened(heard: Subject(Heard)) -> client.Client {
  use message <- next(heard)
  case message {
    Open(connection) -> Ok(connection)
    _ -> Error(Nil)
  }
}

/// The connection of a worker that is listening: its callback is registered
/// once it reports so.
fn listening(heard: Subject(Heard)) -> client.Client {
  let connection = opened(heard)
  use message <- next(heard)
  case message {
    Report(_, channels_ledger.Listening, None) -> Ok(connection)
    _ -> Error(Nil)
  }
}

fn posted(heard: Subject(Heard)) -> #(Pair, String, Int, process.Pid) {
  use message <- next(heard)
  case message {
    Post(pair, body, debounce_ms, pid) -> Ok(#(pair, body, debounce_ms, pid))
    _ -> Error(Nil)
  }
}

/// Whether anything `pick` takes is heard within `within_ms`.
fn hears(
  heard: Subject(Heard),
  within_ms: Int,
  pick: fn(Heard) -> Bool,
) -> Bool {
  hears_until(heard, albedo_clock.monotonic_ms() + within_ms, pick)
}

fn hears_until(
  heard: Subject(Heard),
  deadline: Int,
  pick: fn(Heard) -> Bool,
) -> Bool {
  let left = int.max(deadline - albedo_clock.monotonic_ms(), 0)
  case process.receive(heard, left) {
    Error(Nil) -> False
    Ok(message) -> pick(message) || hears_until(heard, deadline, pick)
  }
}

fn start(key: String, facts: Facts) -> #(process.Pid, Subject(Heard)) {
  save(key, facts)
  let heard = process.new_subject()
  let assert Ok(manager) = channels_manager.start(seams(key, heard))
  #(manager.pid, heard)
}

fn stop(manager: process.Pid) -> Nil {
  let monitor = process.monitor(manager)
  // `actor.start` links the manager to the test process that started it.
  process.unlink(manager)
  process.kill(manager)
  let _ =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(channel_support.wait_ms)
  Nil
}

/// Waits for the client to end, as a closed connection's does.
fn ended(connection: client.Client) -> Bool {
  let monitor = process.monitor(client.pid(connection))
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(_) { True })
  |> process.selector_receive(channel_support.wait_ms)
  |> result.unwrap(False)
}

const pair = #("s1", "fake")

pub fn a_pushed_event_is_posted_for_its_pair_by_the_worker_test() -> Nil {
  let #(manager, heard) =
    start("posted", Facts([#("fake", "f1")], [pair], True, [], []))
  let connection = listening(heard)
  channel_support.push(connection, early: [], frames: [
    channel_support.notification("hello from the fake", [#("chat_id", "C1")]),
    // A notification with nothing to read is dropped, and listening goes on.
    channel_support.frame("notifications/claude/channel", Error(Nil)),
    channel_support.notification("and again", []),
  ])
  let #(to, body, debounce_ms, poster) = posted(heard)
  to |> should.equal(pair)
  body |> should.equal("[mcp:fake chat_id=\"C1\"]\nhello from the fake")
  debounce_ms |> should.equal(1500)
  // The pair's worker posts, never the client's own loop, which a server's
  // request would wait behind.
  poster |> should.not_equal(client.pid(connection))
  posted(heard).1 |> should.equal("[mcp:fake]\nand again")
  stop(manager)
}

/// Only a subscribed pair is listened to: with none stored, the settings are
/// not even read, and no server is opened.
pub fn nothing_is_opened_or_read_without_a_subscription_test() -> Nil {
  let key = "unsubscribed"
  let #(manager, heard) = start(key, Facts([#("fake", "f1")], [], True, [], []))
  // Two ticks pass.
  hears(heard, 4500, fn(_) { True }) |> should.be_false
  save(key, Facts([#("fake", "f1")], [pair], True, [], []))
  let _ = listening(heard)
  stop(manager)
}

pub fn an_unsubscribed_pair_closes_its_connection_test() -> Nil {
  let key = "closes"
  let #(manager, heard) =
    start(key, Facts([#("fake", "f1")], [pair], True, [], []))
  let connection = listening(heard)
  save(key, Facts([#("fake", "f1")], [], True, [], []))
  ended(connection) |> should.be_true
  stop(manager)
}

/// A session that stopped taking MCP events keeps its subscription and loses
/// its listener; one that ended loses the subscription too.
pub fn a_suspended_session_is_not_listened_to_and_an_ended_one_is_removed_test() -> Nil {
  let key = "standing"
  let #(manager, heard) =
    start(key, Facts([#("fake", "f1")], [pair], True, [], []))
  let connection = listening(heard)
  save(key, Facts([#("fake", "f1")], [pair], True, ["s1"], []))
  ended(connection) |> should.be_true
  hears(heard, 2500, fn(message) { message == EndSession("s1") })
  |> should.be_false
  save(key, Facts([#("fake", "f1")], [pair], True, [], ["s1"]))
  hears(heard, channel_support.wait_ms, fn(message) {
    message == EndSession("s1")
  })
  |> should.be_true
  stop(manager)
}

pub fn a_server_that_offers_no_channel_is_closed_and_not_reopened_test() -> Nil {
  let key = "unusable"
  let #(manager, heard) =
    start(key, Facts([#("fake", "f1")], [pair], False, [], []))
  ended(opened(heard)) |> should.be_true
  hears(heard, channel_support.wait_ms, fn(message) {
    message == Report(pair, channels_ledger.Unavailable, Some("no channel"))
  })
  |> should.be_true
  // Its configuration has not changed, so it is not opened again.
  hears(heard, 4500, fn(message) {
    case message {
      Open(_) -> True
      _ -> False
    }
  })
  |> should.be_false
  // A changed definition is a new attempt.
  save(key, Facts([#("fake", "f2")], [pair], False, [], []))
  ended(opened(heard)) |> should.be_true
  stop(manager)
}

/// A subscription to a server whose settings no longer offer a channel says
/// so once, and opens nothing.
pub fn a_pair_whose_server_is_not_a_channel_is_reported_once_test() -> Nil {
  let #(manager, heard) = start("unoffered", Facts([], [pair], True, [], []))
  let unoffered = fn(message) {
    case message {
      Report(_, channels_ledger.Unavailable, Some(_)) -> True
      Open(_) -> panic as "a server that offers no channel was opened"
      _ -> False
    }
  }
  hears(heard, channel_support.wait_ms, unoffered) |> should.be_true
  hears(heard, 4500, unoffered) |> should.be_false
  stop(manager)
}

/// A manager that ends takes its listeners with it, so a restarted one never
/// leaves a second listener posting the same events.
pub fn a_listener_ends_with_its_manager_test() -> Nil {
  let #(manager, heard) =
    start("ends", Facts([#("fake", "f1")], [pair], True, [], []))
  let connection = listening(heard)
  stop(manager)
  ended(connection) |> should.be_true
}

/// A worker that does not start in time is killed, and the manager it is
/// linked to lives on and starts another.
pub fn a_worker_that_does_not_start_in_time_leaves_its_manager_running_test() -> Nil {
  let key = "slow-start"
  save(key, Facts([#("fake", "f1")], [pair], True, [], []))
  let heard = process.new_subject()
  let spawned = process.new_subject()
  // Each worker waits for the test before it starts.
  let spawn = fn(run: fn() -> Nil) {
    network_context.spawn(fn() {
      let go = process.new_subject()
      process.send(spawned, #(process.self(), go))
      process.receive_forever(go)
      run()
    })
  }
  let assert Ok(manager) =
    channels_manager.start_spawning(seams(key, heard), spawn)
  process.unlink(manager.pid)
  let manager_down = process.monitor(manager.pid)
  use <- albedo_protect.finally(after: fn() { stop(manager.pid) })
  let assert Ok(#(first, _)) = process.receive(spawned, channel_support.wait_ms)
  let first_down = process.monitor(first)
  let assert Ok(Nil) =
    process.new_selector()
    |> process.select_specific_monitor(first_down, fn(_) { Nil })
    |> process.selector_receive(channel_support.wait_ms)
    as "the worker that did not start was left running"
  let next =
    process.new_selector()
    |> process.select_map(spawned, Ok)
    |> process.select_specific_monitor(manager_down, fn(_) { Error(Nil) })
    |> process.selector_receive(channel_support.wait_ms)
  let assert Ok(Ok(#(_, go))) = next as "the manager ended with its worker"
  process.send(go, Nil)
  let _ = listening(heard)
  Nil
}
