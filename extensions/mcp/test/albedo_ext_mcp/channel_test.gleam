//// The Claude Code channel contract's messaging half: a server declares
//// `capabilities.experimental["claude/channel"]` when it opens, then pushes
//// `notifications/claude/channel` with `{content, meta?}` params per event.
//// These drive the real client against a stdio fake that declares and pushes
//// them, since the capability lives in the open result and the notification
//// arrives over the transport.

import albedo_ext_mcp/client
import albedo_file
import albedo_ports/subprocess
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/result
import gleeunit/should

/// The longest wait for a callback a test expects.
const event_ms = 10_000

/// The fake server's script, relative to the package root `gleam test` runs
/// in, else from the repository root.
fn script() -> String {
  let candidates = [
    "test/albedo_ext_mcp/channel_server.py",
    "../../extensions/mcp/test/albedo_ext_mcp/channel_server.py",
  ]
  case list.find(candidates, albedo_file.is_regular) {
    Ok(found) -> found
    Error(Nil) -> "test/albedo_ext_mcp/channel_server.py"
  }
}

/// The client for a fake server: `mode` is "modern" for a 2026-07-28 server
/// answering server/discover, "legacy" for one opened by initialize, and
/// `declared` says whether the open result carries the channel capability.
fn start(mode: String, declared: Bool) -> client.Client {
  let capability = case declared {
    True -> "1"
    False -> "0"
  }
  let environment =
    subprocess.exact_environment(
      [#("CHANNEL_MODE", mode), #("CHANNEL_CAPABILITY", capability)],
      ["PATH"],
    )
  let python = subprocess.on_path("python3") |> result.unwrap("python3")
  client.start(
    client.Stdio(python, [script()], environment),
    10_000,
    process.self(),
  )
  |> should.be_ok
}

fn stop(started: client.Client) -> Nil {
  let pid = client.pid(started)
  client.close(started)
  let monitor = process.monitor(pid)
  let _ =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(event_ms)
  Nil
}

/// Asks the fake server to push the notification `kind` names.
fn push(started: client.Client, kind: String) -> Nil {
  let params = json.object([#("kind", json.string(kind))]) |> json.to_string
  let _ = client.request(started, "test/push", params, 5000) |> should.be_ok
  Nil
}

/// The `content` a channel notification's params carry.
fn content(params: Dynamic) -> Result(String, Nil) {
  decode.run(params, decode.field("content", decode.string, decode.success))
  |> result.replace_error(Nil)
}

/// The contents of `count` notifications, in the order they arrived.
fn contents(subject: process.Subject(Dynamic), count: Int) -> List(String) {
  collect(subject, count, [])
}

fn collect(
  subject: process.Subject(Dynamic),
  count: Int,
  collected: List(String),
) -> List(String) {
  case count {
    0 -> list.reverse(collected)
    _ ->
      case process.receive(subject, event_ms) {
        Ok(params) ->
          collect(subject, count - 1, [
            result.unwrap(content(params), "<no content>"),
            ..collected
          ])
        Error(Nil) -> list.reverse(collected)
      }
  }
}

/// The `content` and `meta.chat_id` a channel notification's params carry,
/// as its consumer would read them.
fn read_params(params: Dynamic) -> Result(#(String, String), Nil) {
  case
    decode.run(params, decode.field("content", decode.string, decode.success)),
    decode.run(params, decode.at(["meta", "chat_id"], decode.string))
  {
    Ok(content), Ok(chat_id) -> Ok(#(content, chat_id))
    _, _ -> Error(Nil)
  }
}

pub fn declared_capability_marks_a_channel_server_test() -> Nil {
  let started = start("modern", True)
  client.channel(started) |> should.be_true
  client.modern(started) |> should.be_true
  // The capability is experimental, not an extension a modern server
  // negotiates per request.
  client.extension(started, "claude/channel") |> should.equal(None)
  stop(started)
}

pub fn absent_capability_marks_no_channel_test() -> Nil {
  let started = start("modern", False)
  client.channel(started) |> should.be_false
  stop(started)
}

pub fn legacy_initialize_result_declares_a_channel_test() -> Nil {
  let started = start("legacy", True)
  // A legacy server negotiates no extensions at all, and declares the
  // channel capability anyway.
  client.modern(started) |> should.be_false
  client.extension(started, "claude/channel") |> should.equal(None)
  client.channel(started) |> should.be_true
  stop(started)
}

pub fn channel_notification_reaches_the_callback_test() -> Nil {
  let started = start("modern", True)
  let notified = process.new_subject()
  client.on_channel(started, fn(params) { process.send(notified, params) })
  push(started, "channel")
  let assert Ok(Ok(#(content, chat_id))) =
    process.receive(notified, event_ms) |> result.map(read_params)
  content |> should.equal("hello from the server")
  chat_id |> should.equal("C1")
  stop(started)
}

pub fn channel_notification_without_params_reaches_the_callback_test() -> Nil {
  let started = start("modern", True)
  let notified = process.new_subject()
  client.on_channel(started, fn(params) { process.send(notified, params) })
  push(started, "channel-without-params")
  let assert Ok(params) = process.receive(notified, event_ms)
  // Its consumer finds no content to deliver, and the connection lives on.
  read_params(params) |> should.equal(Error(Nil))
  client.request(started, "tools/list", "{}", 5000) |> should.be_ok
  stop(started)
}

pub fn channel_notification_with_odd_params_reaches_the_callback_test() -> Nil {
  let started = start("modern", True)
  let notified = process.new_subject()
  client.on_channel(started, fn(params) { process.send(notified, params) })
  push(started, "channel-with-odd-params")
  let assert Ok(params) = process.receive(notified, event_ms)
  read_params(params) |> should.equal(Error(Nil))
  stop(started)
}

pub fn channel_notification_without_callback_is_dropped_test() -> Nil {
  let started = start("modern", True)
  // Only the list-change hook is registered, so a channel notification has
  // no callback to reach and must change nothing.
  let changed = process.new_subject()
  client.on_change(started, fn() { process.send(changed, Nil) })
  push(started, "channel")
  process.receive(changed, 200) |> should.equal(Error(Nil))
  client.request(started, "tools/list", "{}", 5000) |> should.be_ok
  stop(started)
}

pub fn other_notifications_still_dispatch_test() -> Nil {
  let started = start("modern", True)
  let changed = process.new_subject()
  let notified = process.new_subject()
  client.on_change(started, fn() { process.send(changed, Nil) })
  client.on_channel(started, fn(params) { process.send(notified, params) })
  push(started, "list-changed")
  process.receive(changed, event_ms) |> should.equal(Ok(Nil))
  process.receive(notified, 200) |> should.equal(Error(Nil))
  stop(started)
}

pub fn channel_notifications_pushed_before_registration_are_drained_test() -> Nil {
  let started = start("modern", True)
  // The server pushes as the connection opens, ahead of the listener that
  // registers a message hop later.
  push(started, "two-channels")
  let notified = process.new_subject()
  client.on_channel(started, fn(params) { process.send(notified, params) })
  contents(notified, 2) |> should.equal(["first", "second"])
  stop(started)
}

pub fn channel_backlog_drops_the_oldest_test() -> Nil {
  let started = start("modern", True)
  push(started, "many-channels")
  let notified = process.new_subject()
  client.on_channel(started, fn(params) { process.send(notified, params) })
  // Only the backlog's 32 newest survive, oldest first: m8 through m39.
  let held = contents(notified, 32)
  list.index_map(held, fn(item, index) {
    should.equal(item, "m" <> int.to_string(index + 8))
  })
  process.receive(notified, 200) |> should.equal(Error(Nil))
  stop(started)
}

pub fn undeclared_server_holds_no_channel_backlog_test() -> Nil {
  let started = start("modern", False)
  // A server that never declared the capability has no listener to wait for.
  push(started, "two-channels")
  let notified = process.new_subject()
  client.on_channel(started, fn(params) { process.send(notified, params) })
  process.receive(notified, 200) |> should.equal(Error(Nil))
  client.request(started, "tools/list", "{}", 5000) |> should.be_ok
  stop(started)
}

pub fn registering_again_replaces_and_drains_nothing_test() -> Nil {
  let started = start("modern", True)
  push(started, "two-channels")
  let first = process.new_subject()
  client.on_channel(started, fn(params) { process.send(first, params) })
  contents(first, 2) |> should.equal(["first", "second"])
  let second = process.new_subject()
  client.on_channel(started, fn(params) { process.send(second, params) })
  // The drained backlog is not handed over twice, and the new listener
  // replaces the first.
  process.receive(second, 200) |> should.equal(Error(Nil))
  push(started, "channel")
  process.receive(first, 200) |> should.equal(Error(Nil))
  let assert Ok(params) = process.receive(second, event_ms)
  content(params) |> should.equal(Ok("hello from the server"))
  stop(started)
}
