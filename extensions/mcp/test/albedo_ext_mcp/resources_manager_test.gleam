//// The daemon-owned resource listeners: one worker per watched server holds
//// a persistent client, watches what every listening session watches, and
//// wakes the sessions an update reaches. These drive the manager against the
//// stdio subscription fake, while the stored subscriptions, the settings,
//// and the inbox posting are seams.
////
//// Defects: one connection per session instead of per server; a suspended
//// session's resources still watched or an ended one's kept; a burst of
//// updates to one URI posted more than once; a changed set opening a second
//// connection, or never asked for; an older server not subscribed or
//// unsubscribed per URI, or left holding a URI it refused to drop; a lost
//// connection not listening again on the next; a server without resource
//// subscriptions opened again and again.

import albedo_clock
import albedo_ext_mcp/channels_ledger
import albedo_ext_mcp/channels_manager.{Ended, Listening, Suspended, Unusable}
import albedo_ext_mcp/client
import albedo_ext_mcp/events_config
import albedo_ext_mcp/events_wire
import albedo_ext_mcp/resources_ledger.{type Watch, Watch}
import albedo_ext_mcp/resources_manager.{Opened}
import albedo_ext_mcp/subscription_support as fake
import albedo_process/pinned
import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None}
import gleam/result
import gleeunit/should

/// The facts the seams answer from, in `pinned`, so a test changes them
/// while the manager and its workers run.
type Facts {
  Facts(
    watches: List(Watch),
    /// "modern" or "legacy", as the fake opens.
    mode: String,
    /// Whether the fake lets clients subscribe to its resources.
    subscribe: Bool,
    /// The server definition's fingerprint.
    fingerprint: String,
    suspended: List(String),
    ended: List(String),
  )
}

fn store() -> pinned.Pinned(Facts) {
  pinned.new("albedo_ext_mcp/resources_manager_test")
}

fn save(key: String, facts: Facts) -> Nil {
  pinned.put(store(), key, facts)
}

fn facts(key: String) -> Facts {
  pinned.get(store(), key)
  |> result.unwrap(Facts([], "modern", True, "f1", [], []))
}

/// What a test hears from the seams.
type Heard {
  Open(client.Client)
  Post(String, String)
  Report(List(String), channels_ledger.Status, Option(String))
  EndSession(String)
}

fn capabilities(subscribe: Bool) -> json.Json {
  json.object([
    #("resources", json.object([#("subscribe", json.bool(subscribe))])),
  ])
}

fn seams(key: String, heard: Subject(Heard)) -> resources_manager.Seams {
  resources_manager.Seams(
    watches: fn() { Ok(facts(key).watches) },
    standing: fn(session) {
      let facts = facts(key)
      case
        list.contains(facts.ended, session),
        list.contains(facts.suspended, session)
      {
        True, _ -> Ended
        False, True -> Suspended
        False, False -> Listening
      }
    },
    end_session: fn(session) { process.send(heard, EndSession(session)) },
    config: fn(_) {
      Ok(events_config.Config(
        dynamic.nil(),
        dynamic.nil(),
        facts(key).fingerprint,
        facts(key).fingerprint,
      ))
    },
    // What production's `open` does, against the fake: the worker owns the
    // client, and the test hears of it so it can ask the server to push.
    open: fn(_, _) {
      let Facts(mode:, subscribe:, ..) = facts(key)
      let assert Ok(connection) =
        client.start(
          fake.transport(mode, capabilities(subscribe)),
          fake.wait_ms,
          process.self(),
        )
      process.send(heard, Open(connection))
      case client.resource_updates(connection) {
        False -> {
          client.close(connection)
          Error(Unusable("no resource subscriptions"))
        }
        True ->
          Ok(
            Opened(
              pid: client.pid(connection),
              modern: client.modern(connection),
              watch: fn(uris, notify) {
                client.watch_resources(connection, uris, notify)
              },
              request: fn(method, uri) {
                let params = json.object([#("uri", json.string(uri))])
                client.request(connection, method, json.to_string(params), 5000)
                |> result.replace(Nil)
                |> result.map_error(events_wire.failure_text)
              },
              close: fn() { client.close(connection) },
            ),
          )
      }
    },
    post: fn(server, uri) {
      process.send(heard, Post(server, uri))
      Ok(1)
    },
    report: fn(_, uris, status, detail) {
      process.send(heard, Report(uris, status, detail))
    },
  )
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

/// The connection a worker opened, once it reports `uris` watched.
fn watching(heard: Subject(Heard), uris: List(String)) -> client.Client {
  let connection = opened(heard)
  hears(heard, fake.wait_ms, fn(message) {
    message == Report(uris, channels_ledger.Listening, None)
  })
  |> should.be_true
  connection
}

/// Whether `check` holds within `tries` looks a tenth of a second apart.
fn eventually(check: fn() -> Bool, tries: Int) -> Bool {
  case check(), tries {
    True, _ -> True
    False, 0 -> False
    False, _ -> {
      process.sleep(100)
      eventually(check, tries - 1)
    }
  }
}

/// The next connection a worker opens, skipping what is heard before it.
fn opened(heard: Subject(Heard)) -> client.Client {
  case process.receive(heard, fake.wait_ms) {
    Ok(Open(connection)) -> connection
    Ok(_) -> opened(heard)
    Error(Nil) -> panic as "no connection was opened"
  }
}

fn start(key: String, facts: Facts) -> #(process.Pid, Subject(Heard)) {
  save(key, facts)
  let heard = process.new_subject()
  let assert Ok(manager) = resources_manager.start(seams(key, heard))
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
    |> process.selector_receive(fake.wait_ms)
  Nil
}

fn asked(listen: dynamic.Dynamic) -> List(String) {
  let assert Ok(uris) =
    decode.run(
      listen,
      decode.at(
        ["params", "notifications", "resourceSubscriptions"],
        decode.list(decode.string),
      ),
    )
  uris
}

fn updated(uri: String, listen: Int) -> json.Json {
  fake.notification(
    "notifications/resources/updated",
    json.string("$" <> int.to_string(listen)),
    [#("uri", json.string(uri))],
  )
}

pub fn one_listener_watches_what_every_listening_session_watches_test() -> Nil {
  let watches = [
    Watch("s1", "fake", "file:///b"),
    Watch("s2", "fake", "file:///a"),
    Watch("s2", "fake", "file:///b"),
    Watch("s3", "fake", "file:///suspended"),
    Watch("s4", "fake", "file:///ended"),
  ]
  let #(manager, heard) =
    start(
      "union",
      Facts(watches, "modern", True, "f1", suspended: ["s3"], ended: ["s4"]),
    )
  hears(heard, fake.wait_ms, fn(message) { message == EndSession("s4") })
  |> should.be_true
  let connection = watching(heard, ["file:///a", "file:///b"])
  let assert [listen] = fake.received(connection, "subscriptions/listen")
  asked(listen) |> should.equal(["file:///a", "file:///b"])
  // One server, one connection, however many sessions watch it.
  hears(heard, 4500, fn(message) {
    case message {
      Open(_) -> True
      _ -> False
    }
  })
  |> should.be_false
  stop(manager)
}

pub fn a_burst_of_updates_to_one_uri_wakes_once_test() -> Nil {
  let watches = [
    Watch("s1", "fake", "file:///a"),
    Watch("s1", "fake", "file:///b"),
  ]
  let #(manager, heard) =
    start("burst", Facts(watches, "modern", True, "f1", [], []))
  let connection = watching(heard, ["file:///a", "file:///b"])
  fake.push(connection, [
    updated("file:///a", 0),
    updated("file:///a", 0),
    updated("file:///b", 0),
    updated("file:///a", 0),
  ])
  let posts = fn(uri) { fn(message) { message == Post("fake", uri) } }
  hears(heard, fake.wait_ms, posts("file:///a")) |> should.be_true
  hears(heard, fake.wait_ms, posts("file:///b")) |> should.be_true
  hears(heard, 2000, posts("file:///a")) |> should.be_false
  stop(manager)
}

fn post_count_until(heard: Subject(Heard), deadline: Int) -> Int {
  case int.max(deadline - albedo_clock.monotonic_ms(), 0) {
    0 -> 0
    left ->
      case process.receive(heard, left) {
        Error(Nil) -> 0
        Ok(Post(_, _)) -> 1 + post_count_until(heard, deadline)
        Ok(_) -> post_count_until(heard, deadline)
      }
  }
}

fn post_count(heard: Subject(Heard), within_ms: Int) -> Int {
  post_count_until(heard, albedo_clock.monotonic_ms() + within_ms)
}

pub fn an_uncovered_update_is_dropped_test() -> Nil {
  let watches = [Watch("s1", "fake", "file:///watched")]
  let #(manager, heard) =
    start("uncovered", Facts(watches, "modern", True, "f1", [], []))
  let connection = watching(heard, ["file:///watched"])
  fake.push(connection, [updated("file:///other", 0)])
  hears(heard, 2000, fn(message) {
    case message {
      Post(_, _) -> True
      _ -> False
    }
  })
  |> should.be_false
  stop(manager)
}

pub fn covered_updates_are_bounded_before_flush_test() -> Nil {
  let watches = [Watch("s1", "fake", "file:///watched")]
  let #(manager, heard) =
    start("bounded", Facts(watches, "modern", True, "f1", [], []))
  let connection = watching(heard, ["file:///watched"])
  let frames =
    int.range(from: 0, to: 300, with: [], run: fn(frames, n) {
      [updated("file:///watched/" <> int.to_string(n), 0), ..frames]
    })
  fake.push(connection, frames)
  post_count(heard, 4000) |> should.equal(256)
  stop(manager)
}

pub fn a_changed_set_is_watched_again_on_the_same_connection_test() -> Nil {
  let key = "changed"
  let first = [Watch("s1", "fake", "file:///a")]
  let #(manager, heard) = start(key, Facts(first, "modern", True, "f1", [], []))
  let connection = watching(heard, ["file:///a"])
  let more = [Watch("s2", "fake", "file:///b"), ..first]
  save(key, Facts(more, "modern", True, "f1", [], []))
  hears(heard, fake.wait_ms, fn(message) {
    case message {
      Report(["file:///a", "file:///b"], channels_ledger.Listening, None) ->
        True
      Open(_) -> panic as "a changed set opened a second connection"
      _ -> False
    }
  })
  |> should.be_true
  let assert [_, listen] = fake.received(connection, "subscriptions/listen")
  asked(listen) |> should.equal(["file:///a", "file:///b"])
  stop(manager)
}

pub fn an_older_server_is_subscribed_and_unsubscribed_per_uri_test() -> Nil {
  let key = "legacy"
  let both = [
    Watch("s1", "fake", "file:///a"),
    Watch("s1", "fake", "file:///b"),
  ]
  let #(manager, heard) = start(key, Facts(both, "legacy", True, "f1", [], []))
  let connection = opened(heard)
  hears(heard, fake.wait_ms, fn(message) {
    message == Report(["file:///b"], channels_ledger.Listening, None)
  })
  |> should.be_true
  let uris = requested_uris(connection, _)
  uris("resources/subscribe") |> should.equal(["file:///a", "file:///b"])
  save(key, Facts(list.take(both, 1), "legacy", True, "f1", [], []))
  eventually(fn() { uris("resources/unsubscribe") == ["file:///b"] }, 200)
  |> should.be_true
  fake.received(connection, "subscriptions/listen") |> should.equal([])
  stop(manager)
}

/// The URIs of every `method` request the fake behind `connection` received.
fn requested_uris(connection: client.Client, method: String) -> List(String) {
  fake.received(connection, method)
  |> list.map(fn(message) {
    let assert Ok(uri) =
      decode.run(message, decode.at(["params", "uri"], decode.string))
    uri
  })
}

pub fn an_ended_subscription_stays_unavailable_after_rereport_test() -> Nil {
  let watches = [Watch("s1", "fake", "file:///a")]
  let #(manager, heard) =
    start("rereport-status", Facts(watches, "modern", True, "f1", [], []))
  let connection = watching(heard, ["file:///a"])
  fake.push(connection, [fake.closed(0)])
  hears(heard, fake.wait_ms, fn(message) {
    case message {
      Report(["file:///a"], channels_ledger.Unavailable, _) -> True
      _ -> False
    }
  })
  |> should.be_true
  hears(heard, 31_000, fn(message) {
    message == Report(["file:///a"], channels_ledger.Listening, None)
  })
  |> should.be_false
  stop(manager)
}

pub fn an_unsubscribe_the_server_refuses_reopens_the_connection_test() -> Nil {
  let key = "stuck"
  let both = [
    Watch("s1", "fake", "file:///a"),
    Watch("s1", "fake", "file:///stuck"),
  ]
  let #(manager, heard) = start(key, Facts(both, "legacy", True, "f1", [], []))
  let first = opened(heard)
  hears(heard, fake.wait_ms, fn(message) {
    message == Report(["file:///stuck"], channels_ledger.Listening, None)
  })
  |> should.be_true
  // The fake refuses to drop a URI naming "stuck".
  save(key, Facts(list.take(both, 1), "legacy", True, "f1", [], []))
  let second = opened(heard)
  eventually(fn() { !process.is_alive(client.pid(first)) }, 50)
  |> should.be_true
  eventually(
    fn() { requested_uris(second, "resources/subscribe") == ["file:///a"] },
    200,
  )
  |> should.be_true
  stop(manager)
}

pub fn a_lost_connection_listens_again_on_the_next_test() -> Nil {
  let watches = [Watch("s1", "fake", "file:///a")]
  let #(manager, heard) =
    start("lost", Facts(watches, "modern", True, "f1", [], []))
  let first = watching(heard, ["file:///a"])
  // The server's process ends, as a stdio server that exits does.
  client.close(first)
  let again = opened(heard)
  eventually(fn() { fake.received(again, "subscriptions/listen") != [] }, 200)
  |> should.be_true
  let assert [listen] = fake.received(again, "subscriptions/listen")
  asked(listen) |> should.equal(["file:///a"])
  stop(manager)
}

pub fn a_server_without_resource_subscriptions_is_not_reopened_test() -> Nil {
  let watches = [Watch("s1", "fake", "file:///a")]
  let #(manager, heard) =
    start("unusable", Facts(watches, "modern", False, "f1", [], []))
  hears(heard, fake.wait_ms, fn(message) {
    message
    == Report(
      ["file:///a"],
      channels_ledger.Unavailable,
      option.Some("no resource subscriptions"),
    )
  })
  |> should.be_true
  hears(heard, 4500, fn(message) {
    case message {
      Open(_) -> True
      _ -> False
    }
  })
  |> should.be_false
  stop(manager)
}

/// A server that is not listened to says why again when it is watched again
/// after a tick with nothing watched: its new row starts at connecting.
pub fn a_server_watched_again_says_again_why_it_is_not_listened_to_test() -> Nil {
  let key = "watched-again"
  let watching =
    Facts([Watch("s1", "fake", "file:///a")], "modern", True, "f1", [], [])
  save(key, watching)
  let heard = process.new_subject()
  let reads = process.new_subject()
  let refusal = "unknown configured MCP server"
  let assert Ok(manager) =
    resources_manager.start(
      resources_manager.Seams(
        ..seams(key, heard),
        watches: fn() {
          process.send(reads, Nil)
          Ok(facts(key).watches)
        },
        config: fn(_) { Error(refusal) },
      ),
    )
  let refused = fn(message) {
    case message {
      Report(["file:///a"], channels_ledger.Unavailable, option.Some(detail)) ->
        detail == refusal
      _ -> False
    }
  }
  hears(heard, fake.wait_ms, refused) |> should.be_true
  save(key, Facts([], "modern", True, "f1", [], []))
  // The second read begins after a whole tick with nothing watched.
  reads_after(reads, 2)
  save(key, watching)
  hears(heard, fake.wait_ms, refused) |> should.be_true
  stop(manager.pid)
}

/// Waits for `count` more reads of the watches, one a tick, than were made
/// before.
fn reads_after(reads: Subject(Nil), count: Int) -> Nil {
  case process.receive(reads, 0) {
    Ok(Nil) -> reads_after(reads, count)
    Error(Nil) ->
      list.each(list.repeat(Nil, count), fn(_) {
        let assert Ok(Nil) = process.receive(reads, fake.wait_ms)
          as "the manager stopped reading its watches"
      })
  }
}
