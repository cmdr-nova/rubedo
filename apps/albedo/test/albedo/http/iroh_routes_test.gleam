//// A paired app reaches the daemon only through `http_iroh.browser_route`,
//// the allowlist of request shapes it may make. A shape added by mistake
//// hands a remote browser more of the daemon; one dropped breaks the app.
//// The table below is the complete list, written out by hand, so adding or
//// removing a route is a visible change to this file. The function is
//// compared with the table in both directions over every listed shape, its
//// near misses (another method, the other transport, a segment more or
//// less), and generated paths built from the segments routes use, and the
//// rules that must hold whatever the table says are checked separately.

import albedo/http/http_iroh
import albedo_property
import gleam/http.{
  type Method, Connect, Delete, Get, Head, Options, Other, Patch, Post, Put,
  Trace,
}
import gleam/list
import gleam/string
import qcheck

/// Every request shape a paired app may make: method, path with `*` for one
/// segment of any value, and whether it is a WebSocket upgrade.
const allowed = [
  #(Get, "events", True),
  #(Get, "terminals/*", True),
  #(Get, "auth", False),
  #(Post, "extensions/agents/sessions/*/*", False),
  #(Get, "extensions/artifacts/items", False),
  #(Get, "extensions/artifacts/items/*", False),
  #(Delete, "extensions/artifacts/items/*", False),
  #(Get, "extensions/honcho/sessions/*", False),
  #(Post, "extensions/honcho/sessions/*", False),
  #(Get, "extensions/links/groups", False),
  #(Post, "extensions/links/groups", False),
  #(Delete, "extensions/links/groups", False),
  #(Get, "extensions/mail/sessions/*/queue", False),
  #(Delete, "extensions/mail/sessions/*/queue", False),
  #(Put, "extensions/mail/sessions/*/queue/order", False),
  #(Delete, "extensions/mail/sessions/*/queue/*", False),
  #(Post, "extensions/mail/sessions/*/queue/*/first", False),
  #(Get, "extensions/paperclips/items", False),
  #(Post, "extensions/paperclips/items", False),
  #(Get, "extensions/paperclips/items/*", False),
  #(Patch, "extensions/paperclips/items/*", False),
  #(Delete, "extensions/paperclips/items/*", False),
  #(Get, "extensions/photon/status", False),
  #(Get, "extensions/run/sessions/*/jobs", False),
  #(Get, "extensions/run/sessions/*/jobs/recent", False),
  #(Get, "extensions/run/sessions/*/jobs/*/output", False),
  #(Post, "extensions/run/sessions/*/jobs/*/stop", False),
  #(Get, "extensions/schedule/jobs", False),
  #(Post, "extensions/schedule/jobs", False),
  #(Get, "extensions/schedule/jobs/*", False),
  #(Patch, "extensions/schedule/jobs/*", False),
  #(Delete, "extensions/schedule/jobs/*", False),
  #(Get, "extensions/skills/loads", False),
  #(Get, "extensions/web-search/providers", False),
  #(Get, "extensions/work/items", False),
  #(Post, "extensions/work/items", False),
  #(Get, "extensions/work/items/*", False),
  #(Patch, "extensions/work/items/*", False),
  #(Delete, "extensions/work/items/*", False),
  #(Get, "hosts", False),
  #(Get, "models", False),
  #(Get, "server", False),
  #(Get, "sessions", False),
  #(Get, "sessions/*", False),
  #(Put, "sessions/*", False),
  #(Delete, "sessions/*", False),
  #(Get, "sessions/*/active-output/*", False),
  #(Get, "sessions/*/catalog", False),
  #(Get, "sessions/*/changes", False),
  #(Put, "sessions/*/compactions/*", False),
  #(Get, "sessions/*/compactions/*", False),
  #(Get, "sessions/*/configuration", False),
  #(Patch, "sessions/*/configuration", False),
  #(Get, "sessions/*/context", False),
  #(Get, "sessions/*/context-window", False),
  #(Get, "sessions/*/context/*/sections/*", False),
  #(Get, "sessions/*/events", False),
  #(Get, "sessions/*/fast-mode", False),
  #(Patch, "sessions/*/fast-mode", False),
  #(Get, "sessions/*/files", False),
  #(Get, "sessions/*/history", False),
  #(Get, "sessions/*/history/content", False),
  #(Get, "sessions/*/history/*", False),
  #(Get, "sessions/*/history/*/*", False),
  #(Put, "sessions/*/inputs/*", False),
  #(Get, "sessions/*/inputs/*", False),
  #(Post, "sessions/*/inputs/*/cancel", False),
  #(Post, "sessions/*/inputs/*/edit", False),
  #(Post, "sessions/*/inputs/*/hold", False),
  #(Delete, "sessions/*/inputs/*/hold", False),
  #(Post, "sessions/*/interrupt", False),
  #(Post, "sessions/*/kernel/restart", False),
  #(Post, "sessions/*/kernel/upgrade", False),
  #(Get, "sessions/*/media", False),
  #(Post, "sessions/*/media/shake", False),
  #(Post, "sessions/*/reload", False),
  #(Get, "sessions/*/requests", False),
  #(Post, "sessions/*/rewind", False),
  #(Put, "sessions/*/shell-commands/*", False),
  #(Get, "sessions/*/shell-commands/*", False),
  #(Get, "sessions/*/shell-commands/*/output", False),
  #(Post, "sessions/*/shell-commands/*/stop", False),
  #(Put, "sessions/*/side-questions/*", False),
  #(Patch, "sessions/*/side-questions/*", False),
  #(Post, "sessions/*/side-questions/*/cancel", False),
  #(Get, "sessions/*/status", False),
  #(Post, "sessions/*/title-generation", False),
  #(Put, "sessions/*/uploads/*", False),
  #(Put, "sessions/*/visits/*", False),
  #(Post, "sessions/*/workspace", False),
  #(Get, "settings", False),
  #(Get, "settings/capabilities", False),
  #(Get, "settings/extension_settings", False),
  #(Get, "settings/extensions", False),
  #(Get, "settings/mcp", False),
  #(Get, "settings/models", False),
  #(Get, "settings/providers", False),
  #(Get, "settings/ui", False),
  #(Get, "storage", False),
  #(Delete, "terminals/*", False),
  #(Get, "usage", False),
  #(Get, "workspaces", False),
]

/// The pairing management routes the daemon serves, none of which a paired
/// app may call.
const management = [
  "server/iroh", "server/iroh/invitations", "server/iroh/browsers",
  "server/iroh/browsers/*", "server/iroh/browsers/*/connected",
  "server/iroh/ready", "server/iroh/redeem",
]

const methods = [
  Get,
  Post,
  Put,
  Patch,
  Delete,
  Head,
  Options,
  Trace,
  Connect,
  Other("GET"),
  Other("get"),
  Other("PROPFIND"),
]

/// Values a `*` segment is filled with: ordinary, empty, dot segments,
/// percent-encoded ones, and route words.
const fillers = ["x", "", ".", "..", "%2e%2e", "%2F", "server", "iroh"]

/// Segments that are not route words but look like them or like traversal.
const strangers = [
  "", ".", "..", "%2e", "%2E%2E", "a%2Fb", "EVENTS", "events ", "Settings",
  "iroh", "invitations", "redeem", "ready", "browsers", "connected",
]

fn shape(path: String) -> List(String) {
  string.split(path, "/")
}

fn matches(pattern: List(String), path: List(String)) -> Bool {
  case pattern, path {
    [], [] -> True
    ["*", ..pattern], [_, ..path] -> matches(pattern, path)
    [want, ..pattern], [got, ..path] -> want == got && matches(pattern, path)
    _, _ -> False
  }
}

/// The table with each path split once. Splitting inside the comparison made
/// the exhaustive test spend its time in `string.split`.
fn table() -> List(#(Method, List(String), Bool)) {
  list.map(allowed, fn(entry) { #(entry.0, shape(entry.1), entry.2) })
}

fn listed(
  table: List(#(Method, List(String), Bool)),
  method: Method,
  path: List(String),
  websocket: Bool,
) -> Bool {
  list.any(table, fn(entry) {
    entry.0 == method && entry.2 == websocket && matches(entry.1, path)
  })
}

fn vocabulary() -> List(String) {
  list.flat_map(allowed, fn(entry) { shape(entry.1) })
  |> list.filter(fn(segment) { segment != "*" })
  |> list.append(strangers)
  |> list.unique
}

fn agree(
  table: List(#(Method, List(String), Bool)),
  method: Method,
  path: List(String),
  websocket: Bool,
) -> Nil {
  assert http_iroh.browser_route(method, path, websocket)
    == listed(table, method, path, websocket)
    as string.inspect(#(method, path, websocket))
}

fn fill(pattern: List(String), filler: String) -> List(String) {
  list.map(pattern, fn(segment) {
    case segment {
      "*" -> filler
      _ -> segment
    }
  })
}

/// Every listed shape and its near misses: each method, both transports, a
/// segment added in front, at the end, or in place of a `*`, and the last
/// segment dropped.
pub fn the_allowlist_is_exactly_the_table_test() -> Nil {
  let words = vocabulary()
  let table = table()
  list.each(management, fn(route) {
    list.each(fillers, fn(filler) {
      let path = fill(shape(route), filler)
      list.each(methods, fn(method) {
        agree(table, method, path, True)
        agree(table, method, path, False)
      })
    })
  })
  list.each(allowed, fn(entry) {
    let pattern = shape(entry.1)
    list.each(fillers, fn(filler) {
      let path = fill(pattern, filler)
      list.each(methods, fn(method) {
        agree(table, method, path, True)
        agree(table, method, path, False)
      })
      let shorter = list.take(path, list.length(path) - 1)
      agree(table, entry.0, shorter, entry.2)
      list.each(words, fn(word) {
        agree(table, entry.0, [word, ..path], entry.2)
        agree(table, entry.0, list.append(path, [word]), entry.2)
        agree(table, entry.0, fill(pattern, word), entry.2)
      })
    })
  })
}

fn method() -> qcheck.Generator(Method) {
  let assert [first, ..rest] = methods
  qcheck.from_generators(qcheck.return(first), list.map(rest, qcheck.return))
}

fn segment() -> qcheck.Generator(String) {
  let assert [first, ..rest] = vocabulary()
  qcheck.from_weighted_generators(
    #(1, qcheck.string()),
    list.map([first, ..rest], fn(word) { #(1, qcheck.return(word)) }),
  )
}

/// A listed shape with its `*` filled in.
fn listed_path() -> qcheck.Generator(List(String)) {
  let assert [first, ..rest] = list.map(allowed, fn(entry) { shape(entry.1) })
  use pattern <- qcheck.bind(qcheck.from_generators(
    qcheck.return(first),
    list.map(rest, qcheck.return),
  ))
  qcheck.map(segment(), fill(pattern, _))
}

fn path() -> qcheck.Generator(List(String)) {
  qcheck.from_weighted_generators(
    #(4, qcheck.generic_list(segment(), qcheck.bounded_int(0, 8))),
    [
      #(4, listed_path()),
      #(1, qcheck.generic_list(segment(), qcheck.bounded_int(40, 200))),
    ],
  )
}

fn request() -> qcheck.Generator(#(Method, List(String), Bool)) {
  qcheck.tuple3(method(), path(), qcheck.bool())
}

pub fn generated_requests_agree_with_the_table_test() -> Nil {
  let table = table()
  albedo_property.run(3000, request(), fn(request) {
    let #(method, path, websocket) = request
    agree(table, method, path, websocket)
  })
}

/// Pairing management stays with the computer's owner, whatever is listed.
pub fn nothing_under_server_iroh_is_reachable_test() -> Nil {
  let assert [first, ..rest] =
    list.map(management, fn(route) { list.drop(shape(route), 2) })
  let tail =
    qcheck.from_weighted_generators(#(1, path()), [
      #(
        1,
        qcheck.bind(
          qcheck.from_generators(
            qcheck.return(first),
            list.map(rest, qcheck.return),
          ),
          fn(pattern) { qcheck.map(segment(), fill(pattern, _)) },
        ),
      ),
    ])
  let generator = qcheck.tuple3(method(), tail, qcheck.bool())
  albedo_property.run(2000, generator, fn(request) {
    let #(method, rest, websocket) = request
    assert !http_iroh.browser_route(
      method,
      ["server", "iroh", ..rest],
      websocket,
    )
  })
}

/// A paired app may read settings but never change them.
pub fn settings_are_read_only_test() -> Nil {
  albedo_property.run(2000, request(), fn(request) {
    let #(method, rest, websocket) = request
    assert method == Get
      || !http_iroh.browser_route(method, ["settings", ..rest], websocket)
  })
}

/// Only the event stream and a terminal are WebSockets, and they are only
/// that.
pub fn websockets_reach_only_events_and_terminals_test() -> Nil {
  albedo_property.run(2000, request(), fn(request) {
    let #(method, path, _) = request
    let socket = case method, path {
      Get, ["events"] | Get, ["terminals", _] -> True
      _, _ -> False
    }
    assert http_iroh.browser_route(method, path, True) == socket
    assert !socket || !http_iroh.browser_route(method, path, False)
  })
}
