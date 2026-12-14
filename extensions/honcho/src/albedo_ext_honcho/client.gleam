//// Honcho's v3 REST protocol. Each message has an Albedo source key in its
//// metadata. A successful lookup can reconcile a lost write receipt; an
//// empty lookup alone cannot prove an earlier request never committed.

import albedo_bytes/scalars
import albedo_clock
import albedo_ext_honcho/config.{type Destination}
import albedo_http
import albedo_sdk/network
import albedo_sdk/network_context
import gleam/bit_array
import gleam/bool
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type Failure {
  Retry(String)
  Refused(String)
  Unknown(String)
  Absent(String)
}

pub fn describe(error: Failure) -> String {
  case error {
    Retry(reason) | Refused(reason) | Unknown(reason) | Absent(reason) -> reason
  }
}

type Request {
  Query(check: fn() -> Result(Nil, String))
  CreateMessage(claim: fn() -> Result(Nil, String))
}

type Budget {
  Budget(total_ms: Int, header_ms: Int)
}

const connect_ms = 3000

const normal = Budget(total_ms: 10_000, header_ms: connect_ms)

fn failed(request: Request, reason: String) -> Failure {
  case request {
    Query(_) -> Retry(reason)
    CreateMessage(_) -> Unknown(reason)
  }
}

fn post(
  dest: Destination,
  path: String,
  body: json.Json,
  decoder: decode.Decoder(a),
  request: Request,
  budget: Budget,
) -> Result(a, Failure) {
  use key <- result.try(config.api_key(dest) |> result.map_error(Refused))
  let deadline = albedo_clock.monotonic_ms() + budget.total_ms
  use conn <- result.try(open_connection(dest, path, key, body, request, budget))
  use <- albedo_http.with_connection_discard_errors(conn)
  use head <- result.try(receive_headers(conn, deadline, request))
  decode_response(conn, deadline, head, decoder, request)
}

fn open_connection(
  dest: Destination,
  path: String,
  key: String,
  body: json.Json,
  request: Request,
  budget: Budget,
) -> Result(albedo_http.Connection, Failure) {
  use route <- result.try(
    network.resolve(network.Extension("honcho")) |> result.map_error(Refused),
  )
  let guard = case request {
    CreateMessage(claim) | Query(claim) -> Some(fn(_) { claim() })
  }
  albedo_http.open_once_with_timeouts(
    albedo_http.Options(..network_context.connection_options(), route:, guard:),
    dest.endpoint <> "/v3/workspaces" <> path,
    [
      #("authorization", "Bearer " <> key),
      #("accept", "application/json"),
      #("content-type", "application/json"),
    ],
    json.to_string_tree(body),
    connect_ms: int.min(budget.total_ms, connect_ms),
    header_ms: budget.header_ms,
  )
  |> result.map_error(fn(error) {
    case error {
      albedo_http.RequestRefused(reason) -> Refused(reason)
      albedo_http.TimedOut ->
        failed(request, "Honcho request timed out during connection setup")
      _ -> failed(request, "Honcho request did not complete")
    }
  })
}

fn receive_headers(
  conn: albedo_http.Connection,
  deadline: Int,
  request: Request,
) -> Result(albedo_http.Message, Failure) {
  albedo_http.receive_until(conn, deadline)
  |> result.map_error(fn(error) {
    case error {
      albedo_http.TimedOut ->
        failed(request, "Timed out waiting for Honcho response headers")
      _ -> failed(request, "Missing Honcho response")
    }
  })
}

fn decode_response(
  conn: albedo_http.Connection,
  deadline: Int,
  head: albedo_http.Message,
  decoder: decode.Decoder(a),
  request: Request,
) -> Result(a, Failure) {
  case head {
    albedo_http.Headers(code, _, final) if code >= 200 && code < 300 ->
      decode_success_body(conn, deadline, final, decoder, request)
    albedo_http.Headers(code, _, _) -> Error(http_status_failure(request, code))
    _ -> Error(failed(request, "Missing Honcho response headers"))
  }
}

fn decode_success_body(
  conn: albedo_http.Connection,
  deadline: Int,
  final: Bool,
  decoder: decode.Decoder(a),
  request: Request,
) -> Result(a, Failure) {
  use bytes <- result.try(
    case final {
      True -> Ok(<<>>)
      False -> read_body(conn, deadline, 1_048_576, [])
    }
    |> result.map_error(failed(request, _)),
  )
  use text <- result.try(
    bit_array.to_string(bytes)
    |> result.replace_error(failed(request, "Invalid Honcho response encoding")),
  )
  json.parse(text, decoder)
  |> result.replace_error(failed(request, "Unexpected Honcho response format"))
}

fn http_status_failure(request: Request, code: Int) -> Failure {
  let status = "Honcho returned HTTP " <> int.to_string(code)
  case code {
    404 -> Absent(status)
    429 -> Retry(status)
    408 | 425 -> failed(request, status)
    code if code >= 500 -> failed(request, status)
    _ -> Refused(status)
  }
}

fn read_body(
  conn: albedo_http.Connection,
  deadline: Int,
  remaining: Int,
  chunks: List(BitArray),
) -> Result(BitArray, String) {
  case albedo_http.receive_until(conn, deadline) {
    Ok(albedo_http.Data(bytes, final)) -> {
      let left = remaining - bit_array.byte_size(bytes)
      case left, final {
        n, _ if n < 0 -> Error("Oversized Honcho response")
        _, True -> Ok(bit_array.concat(list.reverse([bytes, ..chunks])))
        _, False -> read_body(conn, deadline, left, [bytes, ..chunks])
      }
    }
    Error(albedo_http.TimedOut) ->
      Error("Timed out reading Honcho response body")
    _ -> Error("Incomplete Honcho response")
  }
}

fn workspace(dest: Destination) -> String {
  "/" <> dest.workspace
}

fn session(dest: Destination, id: String) -> String {
  workspace(dest) <> "/sessions/" <> id
}

fn human(dest: Destination) -> String {
  workspace(dest) <> "/peers/" <> dest.human
}

fn id_body(id: String) -> json.Json {
  json.object([#("id", json.string(id))])
}

fn identity(
  dest: Destination,
  path: String,
  body: json.Json,
  id: String,
  check: fn() -> Result(Nil, String),
) -> Result(Nil, Failure) {
  use got <- result.try(post(
    dest,
    path,
    body,
    decode.at(["id"], decode.string),
    Query(check),
    normal,
  ))
  case got == id {
    True -> Ok(Nil)
    False -> Error(Refused("Honcho returned a different resource ID"))
  }
}

pub fn ensure(
  dest: Destination,
  remote_session: String,
  check: fn() -> Result(Nil, String),
) -> Result(Nil, Failure) {
  use <- bool.guard(
    when: !config.valid_id(remote_session),
    return: Error(Refused("Invalid Honcho session ID")),
  )
  use _ <- result.try(identity(
    dest,
    "",
    id_body(dest.workspace),
    dest.workspace,
    check,
  ))
  let peers = workspace(dest) <> "/peers"
  use _ <- result.try(identity(
    dest,
    peers,
    id_body(dest.human),
    dest.human,
    check,
  ))
  use _ <- result.try(identity(
    dest,
    peers,
    id_body(dest.assistant),
    dest.assistant,
    check,
  ))
  // Queued and backfilled messages keep their original timestamps.
  let membership = fn(observe) {
    json.object([
      #("observe_me", json.bool(observe)),
      #("joined_at", json.string("1970-01-01T00:00:00Z")),
    ])
  }
  let members =
    json.object([
      #(dest.human, membership(True)),
      #(dest.assistant, membership(False)),
    ])
  identity(
    dest,
    workspace(dest) <> "/sessions",
    json.object([
      #("id", json.string(remote_session)),
      #("peers", members),
    ]),
    remote_session,
    check,
  )
}

pub fn representation(
  dest: Destination,
  query: String,
  check: fn() -> Result(Nil, String),
) -> Result(String, Failure) {
  let body =
    json.object([
      #("search_query", json.string(scalars.take(query, 10_000))),
      #("max_conclusions", json.int(8)),
    ])
  post(
    dest,
    human(dest) <> "/representation",
    body,
    decode.at(["representation"], decode.string),
    Query(check),
    Budget(total_ms: 1500, header_ms: 1500),
  )
  |> result.map(scalars.take(_, 4000))
}

pub fn chat(
  dest: Destination,
  remote_session: String,
  query: String,
  check: fn() -> Result(Nil, String),
) -> Result(String, Failure) {
  use <- bool.guard(
    !config.valid_id(remote_session),
    Error(Refused("Invalid Honcho session ID")),
  )
  case string.trim(query) == "" || scalars.length(query) > 10_000 {
    True ->
      Error(Refused("Honcho chat requires a query of 1 to 10000 characters"))
    False -> {
      let body =
        json.object([
          #("query", json.string(query)),
          #("session_id", json.string(remote_session)),
        ])
      post(
        dest,
        human(dest) <> "/chat",
        body,
        decode.at(["content"], decode.string),
        Query(check),
        Budget(total_ms: 60_000, header_ms: 60_000),
      )
      |> result.map(scalars.take(_, 16_000))
    }
  }
}

fn source_metadata(key: String) -> json.Json {
  json.object([#("albedo_source", json.string(key))])
}

fn receipt() -> decode.Decoder(#(String, String)) {
  use id <- decode.field("id", decode.string)
  use source <- decode.field(
    "metadata",
    decode.at(["albedo_source"], decode.string),
  )
  decode.success(#(id, source))
}

pub fn find(
  dest: Destination,
  remote_session: String,
  source_key: String,
  check: fn() -> Result(Nil, String),
) -> Result(Option(String), Failure) {
  let body =
    json.object([
      #("filters", json.object([#("metadata", source_metadata(source_key))])),
    ])
  use matches <- result.try(post(
    dest,
    session(dest, remote_session) <> "/messages/list?size=2",
    body,
    decode.at(["items"], decode.list(receipt())),
    Query(check),
    normal,
  ))
  case matches {
    [] -> Ok(None)
    [#(id, key)] if key == source_key && id != "" -> Ok(Some(id))
    _ -> Error(Refused("Honcho returned conflicting source receipts"))
  }
}

/// Read exactly the acknowledged part, including edits the remote retained.
pub fn copy_part(
  dest: Destination,
  remote: String,
  key: String,
  id: String,
  check: fn() -> Result(Nil, String),
) -> Result(#(String, String, Option(String)), Failure) {
  let item = {
    use receipt <- decode.then(receipt())
    use peer <- decode.field("peer_id", decode.string)
    use content <- decode.field("content", decode.string)
    use stamp <- decode.field("created_at", decode.string)
    decode.success(#(receipt, peer, content, stamp))
  }
  use matches <- result.try(post(
    dest,
    session(dest, remote) <> "/messages/list?size=2",
    json.object([
      #("filters", json.object([#("metadata", source_metadata(key))])),
    ]),
    decode.at(["items"], decode.list(item)),
    Query(check),
    normal,
  ))
  case matches {
    [#(#(found, source), peer, content, stamp)]
      if found == id
      && source == key
      && { peer == dest.human || peer == dest.assistant }
    -> Ok(#(peer, content, Some(stamp)))
    [] -> Error(Retry("Honcho has not returned the fork source receipt yet"))
    _ -> Error(Refused("Honcho fork source message does not match its receipt"))
  }
}

pub fn create(
  dest: Destination,
  remote_session: String,
  peer: String,
  source_key: String,
  content: String,
  timestamp: Option(String),
  copied: Bool,
  claim: fn() -> Result(Nil, String),
) -> Result(String, Failure) {
  let fields = [
    #("peer_id", json.string(peer)),
    #("content", json.string(content)),
    #("metadata", source_metadata(source_key)),
  ]
  let fields = case copied {
    True -> [
      #(
        "configuration",
        json.object([
          #("reasoning", json.object([#("enabled", json.bool(False))])),
        ]),
      ),
      ..fields
    ]
    False -> fields
  }
  let message =
    json.object(case timestamp {
      None -> fields
      Some(stamp) -> [#("created_at", json.string(stamp)), ..fields]
    })
  use receipts <- result.try(post(
    dest,
    session(dest, remote_session) <> "/messages",
    json.object([
      #("messages", json.array([message], fn(item) { item })),
    ]),
    decode.list(receipt()),
    CreateMessage(claim),
    normal,
  ))
  case receipts {
    [#(id, key)] if id != "" && key == source_key -> Ok(id)
    _ -> Error(Unknown("Honcho did not acknowledge the submitted source"))
  }
}
