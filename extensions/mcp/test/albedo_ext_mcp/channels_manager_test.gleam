//// The daemon-owned channel listeners: one worker per (session, server) holds
//// a persistent client for a server whose settings turn its channel on, and
//// posts what it pushes. These drive the manager against a stdio fake that
//// declares the capability and pushes exactly the frames a test names, while
//// the settings, the session list, and the inbox posting are seams.

import albedo_ext_mcp/channels_manager
import albedo_ext_mcp/client
import albedo_file
import albedo_ports/subprocess
import albedo_process/pinned
import albedo_sdk/input
import albedo_sdk/letter
import gleam/dynamic
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/result
import gleeunit/should

/// The longest wait a test allows for a step it expects.
const wait_ms = 20_000

/// The facts the seams answer from. They live in `pinned`, so the test
/// changes them while the manager and its workers run.
type Facts {
  Facts(
    /// The servers the settings ask to listen to.
    servers: List(channels_manager.Server),
    /// The sessions that take channel events now.
    sessions: List(String),
    /// Whether the fake declares the channel capability when it opens.
    declared: Bool,
    /// The quiet window the settings name.
    debounce_ms: Int,
    /// The sessions that ended, which stand as Ended even while they are
    /// still listed, as one the manager has not reconciled yet does.
    ended: List(String),
  )
}

fn store() -> pinned.Pinned(Facts) {
  pinned.new("albedo_ext_mcp/channels_manager_test")
}

fn save(key: String, facts: Facts) -> Nil {
  pinned.put(store(), key, facts)
}

/// A counter of the seams' session listings, in its own namespace so a record
/// never rewrites the facts a test is changing.
fn counters() -> pinned.Pinned(Int) {
  pinned.new("albedo_ext_mcp/channels_manager_test/counts")
}

fn count_listing(key: String) -> Nil {
  let listed = pinned.get(counters(), key) |> result.unwrap(0)
  pinned.put(counters(), key, listed + 1)
}

fn listings(key: String) -> Int {
  pinned.get(counters(), key) |> result.unwrap(0)
}

fn facts(key: String) -> Facts {
  pinned.get(store(), key)
  |> result.unwrap(
    Facts([], [], False, channels_manager.default_debounce_ms, []),
  )
}

fn server(fingerprint: String) -> channels_manager.Server {
  channels_manager.Server(
    name: "fake",
    definition: dynamic.nil(),
    secret: dynamic.nil(),
    fingerprint: fingerprint,
  )
}

/// The fake's script, relative to the package root `gleam test` runs in, else
/// from the repository root.
fn script() -> String {
  let candidates = [
    "test/albedo_ext_mcp/channels_server.py",
    "../../extensions/mcp/test/albedo_ext_mcp/channels_server.py",
  ]
  case list.find(candidates, albedo_file.is_regular) {
    Ok(found) -> found
    Error(Nil) -> result.unwrap(list.first(candidates), "")
  }
}

fn transport(declared: Bool) -> client.Transport {
  let environment =
    subprocess.exact_environment(
      [
        #("CHANNELS_CAPABILITY", case declared {
          True -> "1"
          False -> "0"
        }),
      ],
      ["PATH"],
    )
  let python = subprocess.on_path("python3") |> result.unwrap("python3")
  client.Stdio(python, [script()], environment)
}

/// What production's opener does, against the fake: the worker opening it owns
/// the client, and the test receives it so it can ask the server to push.
fn open(
  declared: Bool,
  handoff: process.Subject(client.Client),
) -> Result(channels_manager.Opened, String) {
  case client.start(transport(declared), wait_ms, process.self()) {
    Error(_) -> Error("the fake channel server did not open")
    Ok(connection) -> {
      process.send(handoff, connection)
      Ok(
        channels_manager.Opened(
          channel: client.channel(connection),
          pid: client.pid(connection),
          listen: fn(notify) { client.on_channel(connection, notify) },
          close: fn() { client.close(connection) },
        ),
      )
    }
  }
}

fn seams(
  key: String,
  handoff: process.Subject(client.Client),
  posted: process.Subject(#(channels_manager.Post, process.Pid)),
) -> channels_manager.Seams {
  channels_manager.Seams(
    config: fn() {
      let facts = facts(key)
      Ok(channels_manager.Config(facts.servers, facts.debounce_ms, []))
    },
    sessions: fn() {
      count_listing(key)
      Ok(facts(key).sessions)
    },
    standing: fn(session) {
      let facts = facts(key)
      case
        list.contains(facts.ended, session),
        list.contains(facts.sessions, session)
      {
        True, _ -> channels_manager.Ended
        False, True -> channels_manager.Listening
        _, _ -> channels_manager.Suspended
      }
    },
    open: fn(_server) { open(facts(key).declared, handoff) },
    post: fn(post) {
      // The process that posts matters: it must be the pair's worker, never
      // the client's own loop, which a server's ping would wait behind.
      process.send(posted, #(post, process.self()))
      Ok(True)
    },
  )
}

fn notification(content: String, meta: List(#(String, String))) -> json.Json {
  json.object([
    #("jsonrpc", json.string("2.0")),
    #("method", json.string("notifications/claude/channel")),
    #(
      "params",
      json.object([
        #("content", json.string(content)),
        #(
          "meta",
          json.object(
            list.map(meta, fn(pair) { #(pair.0, json.string(pair.1)) }),
          ),
        ),
      ]),
    ),
  ])
}

/// Asks the fake to push `frames`, after the connection is ready.
fn push(connection: client.Client, frames: List(json.Json)) -> Nil {
  let params =
    json.object([#("frames", json.array(frames, fn(frame) { frame }))])
    |> json.to_string
  let _ = client.request(connection, "test/push", params, wait_ms)
  Nil
}

fn stop_manager(pid: process.Pid) -> Nil {
  let monitor = process.monitor(pid)
  // `actor.start` links the manager to the test process that started it.
  process.unlink(pid)
  process.kill(pid)
  let _ =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(wait_ms)
  Nil
}

fn await(check: fn() -> Bool, what: String, remaining: Int) -> Nil {
  case check(), remaining > 0 {
    True, _ -> Nil
    False, True -> {
      process.sleep(20)
      await(check, what, remaining - 20)
    }
    False, False -> panic as what
  }
}

fn dead(pid: process.Pid) -> Bool {
  process.is_alive(pid) == False
}

pub fn a_pushed_event_reaches_the_inbox_filed_under_its_pair_test() -> Nil {
  let key = "a_pushed_event_reaches_the_inbox_filed_under_its_pair"
  save(key, Facts([server("f1")], ["s1"], True, 1500, []))
  let handoff = process.new_subject()
  let posted = process.new_subject()
  let assert Ok(manager) = channels_manager.start(seams(key, handoff, posted))
  let assert Ok(connection) = process.receive(handoff, wait_ms)
  // The worker registers its callback as soon as the open returns, and a
  // notification that arrives before that has nowhere to go.
  process.sleep(300)
  push(connection, [
    notification("hello from the fake", [#("chat_id", "C1")]),
    notification("and again", []),
  ])
  let assert Ok(#(first, poster)) = process.receive(posted, wait_ms)
  // The pair's worker posts, never the client's own loop.
  poster |> should.not_equal(client.pid(connection))
  first.session |> should.equal("s1")
  first.group |> should.equal("mcp-channel:fake")
  first.debounce_ms |> should.equal(1500)
  first.input.from |> should.equal(input.Outside("mcp"))
  first.input.kind |> should.equal(letter.Event)
  first.input.delivery |> should.equal(letter.AfterTurn)
  first.input.text
  |> should.equal("[mcp:fake chat_id=\"C1\"]\nhello from the fake")
  let assert Ok(#(second, _)) = process.receive(posted, wait_ms)
  second.input.text |> should.equal("[mcp:fake]\nand again")
  // Two notifications carry two keys, so neither is filed as a repeat of the
  // other, and both are filed under the pair's group.
  let assert [first_key, second_key] =
    list.map([first.input.key, second.input.key], fn(entry) {
      case entry {
        input.Filed(id, under) -> {
          under |> should.equal("mcp-channel:fake")
          id
        }
        _ -> panic as "the event was not filed"
      }
    })
  first_key |> should.not_equal(second_key)
  stop_manager(manager.pid)
}

pub fn a_notification_without_content_is_dropped_and_listening_continues_test() -> Nil {
  let key = "a_notification_without_content_is_dropped_and_listening_continues"
  save(key, Facts([server("f1")], ["s1"], True, 1500, []))
  let handoff = process.new_subject()
  let posted = process.new_subject()
  let assert Ok(manager) = channels_manager.start(seams(key, handoff, posted))
  let assert Ok(connection) = process.receive(handoff, wait_ms)
  process.sleep(300)
  push(connection, [
    json.object([
      #("jsonrpc", json.string("2.0")),
      #("method", json.string("notifications/claude/channel")),
    ]),
    notification("after the empty one", []),
  ])
  let assert Ok(#(post, _)) = process.receive(posted, wait_ms)
  post.input.text |> should.equal("[mcp:fake]\nafter the empty one")
  // Nothing else was posted for the event that carried no content.
  process.receive(posted, 300) |> should.equal(Error(Nil))
  stop_manager(manager.pid)
}

pub fn a_session_that_stops_selecting_mcp_is_no_longer_listened_to_test() -> Nil {
  let key = "a_session_that_stops_selecting_mcp_is_no_longer_listened_to"
  save(key, Facts([server("f1")], ["s1"], True, 1500, []))
  let handoff = process.new_subject()
  let posted = process.new_subject()
  let assert Ok(manager) = channels_manager.start(seams(key, handoff, posted))
  let assert Ok(connection) = process.receive(handoff, wait_ms)
  // The session deselects MCP: the next reconcile tells the worker to stop,
  // and its connection ends with it.
  save(key, Facts([server("f1")], [], True, 1500, []))
  await(
    fn() { dead(client.pid(connection)) },
    "the listener kept its connection",
    wait_ms,
  )
  stop_manager(manager.pid)
}

pub fn a_closed_session_that_pushes_is_dropped_test() -> Nil {
  let key = "a_closed_session_that_pushes_is_dropped"
  save(key, Facts([server("f1")], ["s1"], True, 1500, []))
  let handoff = process.new_subject()
  let posted = process.new_subject()
  let assert Ok(manager) = channels_manager.start(seams(key, handoff, posted))
  let assert Ok(connection) = process.receive(handoff, wait_ms)
  process.sleep(300)
  push(connection, [notification("while listening", [])])
  let assert Ok(#(_, _)) = process.receive(posted, wait_ms)
  // A push that was already on its way when the session stopped taking events
  // is dropped by the standing check, and one posted afterwards too.
  save(key, Facts([server("f1")], [], True, 1500, []))
  push(connection, [notification("after the session stopped", [])])
  process.receive(posted, 1000) |> should.equal(Error(Nil))
  stop_manager(manager.pid)
}

/// A session that ended while its listener still stands as Listening (the
/// manager has not reconciled yet) posts nothing: the deliver-level standing
/// check answers Ended, and the poster would refuse the write anyway.
pub fn an_ended_session_is_not_posted_to_test() -> Nil {
  let key = "an_ended_session_is_not_posted_to"
  save(key, Facts([server("f1")], ["s1"], True, 1500, []))
  let handoff = process.new_subject()
  let posted = process.new_subject()
  let assert Ok(manager) = channels_manager.start(seams(key, handoff, posted))
  let assert Ok(connection) = process.receive(handoff, wait_ms)
  process.sleep(300)
  push(connection, [notification("before the end", [])])
  let assert Ok(#(first, _)) = process.receive(posted, wait_ms)
  first.input.text |> should.equal("[mcp:fake]\nbefore the end")
  // The session ends but is still listed, so the worker keeps listening long
  // enough to receive one more event, which must not reach the inbox.
  save(key, Facts([server("f1")], ["s1"], True, 1500, ["s1"]))
  push(connection, [notification("after the end", [])])
  process.receive(posted, 2000) |> should.equal(Error(Nil))
  stop_manager(manager.pid)
}

/// With no server asking for a channel and no worker listening, the manager
/// must not enumerate every session every tick for nothing.
pub fn no_channel_server_means_no_session_listing_test() -> Nil {
  let key = "no_channel_server_means_no_session_listing"
  save(key, Facts([], ["s1"], True, 1500, []))
  let handoff = process.new_subject()
  let posted = process.new_subject()
  let assert Ok(manager) = channels_manager.start(seams(key, handoff, posted))
  // Two ticks pass with nothing asking for a channel.
  process.sleep(4500)
  listings(key) |> should.equal(0)
  // A server that asks is read on the next tick, and the sessions with it.
  save(key, Facts([server("f1")], ["s1"], True, 1500, []))
  let assert Ok(_connection) = process.receive(handoff, wait_ms)
  await(
    fn() { listings(key) > 0 },
    "the sessions were never listed for the server that asks",
    wait_ms,
  )
  stop_manager(manager.pid)
}

pub fn a_server_without_the_capability_is_closed_and_not_rearmed_test() -> Nil {
  let key = "a_server_without_the_capability_is_closed_and_not_rearmed"
  save(key, Facts([server("f1")], ["s1"], False, 1500, []))
  let handoff = process.new_subject()
  let posted = process.new_subject()
  let assert Ok(manager) = channels_manager.start(seams(key, handoff, posted))
  let assert Ok(first) = process.receive(handoff, wait_ms)
  await(
    fn() { dead(client.pid(first)) },
    "the closed server kept its client",
    wait_ms,
  )
  // Its configuration has not changed, so it is not asked to open again.
  process.receive(handoff, 4000) |> should.equal(Error(Nil))
  // A changed definition is a new attempt, as the settings ask.
  save(key, Facts([server("f2")], ["s1"], False, 1500, []))
  let assert Ok(second) = process.receive(handoff, wait_ms)
  await(
    fn() { dead(client.pid(second)) },
    "the reopened server kept its client",
    wait_ms,
  )
  stop_manager(manager.pid)
}

pub fn a_stopped_worker_closes_its_connection_test() -> Nil {
  let key = "a_stopped_worker_closes_its_connection"
  save(key, Facts([server("f1")], ["s1"], True, 1500, []))
  let handoff = process.new_subject()
  let posted = process.new_subject()
  let assert Ok(manager) = channels_manager.start(seams(key, handoff, posted))
  let assert Ok(connection) = process.receive(handoff, wait_ms)
  // A manager that ends takes its listeners with it, so a restarted daemon
  // never leaves a second listener posting the same events.
  stop_manager(manager.pid)
  await(
    fn() { dead(client.pid(connection)) },
    "a listener outlived its manager",
    wait_ms,
  )
}

pub fn the_quiet_window_accepts_zero_to_seven_thousand_test() -> Nil {
  channels_manager.debounce_ms(dynamic.int(0)) |> should.equal(0)
  channels_manager.debounce_ms(dynamic.int(7000)) |> should.equal(7000)
  channels_manager.debounce_ms(dynamic.int(1500)) |> should.equal(1500)
  channels_manager.debounce_ms(dynamic.int(7001))
  |> should.equal(channels_manager.default_debounce_ms)
  channels_manager.debounce_ms(dynamic.int(-1))
  |> should.equal(channels_manager.default_debounce_ms)
  channels_manager.debounce_ms(dynamic.nil())
  |> should.equal(channels_manager.default_debounce_ms)
  channels_manager.debounce_ms(dynamic.string("900"))
  |> should.equal(channels_manager.default_debounce_ms)
  channels_manager.default_debounce_ms |> should.equal(1500)
}
