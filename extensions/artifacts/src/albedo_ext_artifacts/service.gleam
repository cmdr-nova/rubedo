//// The artifacts HTTP service: the gallery for clients, and the frame routes
//// `albedo web` forwards pages through (extensions/artifacts/README.md).

import albedo_bytes/scalars
import albedo_clock
import albedo_ext_artifacts/frame
import albedo_ext_artifacts/generated/sql/ledger_sql
import albedo_ext_artifacts/ledger
import albedo_ext_artifacts/waiting
import albedo_process/memo
import albedo_sdk/extension
import albedo_sdk/http_api.{Lit, Param, Rest} as api
import albedo_sdk/priv
import gleam/bit_array
import gleam/bool
import gleam/bytes_tree
import gleam/dict
import gleam/dynamic/decode
import gleam/http.{Delete, Get, Head, Post}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri
import mist

/// The page bridge (priv/artifacts/bridge.js), read once per daemon.
fn bridge() -> Result(String, String) {
  let cache = memo.new("albedo_ext_artifacts/bridge", decode.string)
  case memo.get(cache, "bridge") {
    Ok(source) -> Ok(source)
    Error(Nil) -> {
      use bytes <- result.try(priv.read(["artifacts", "bridge.js"]))
      use source <- result.try(
        bit_array.to_string(bytes)
        |> result.replace_error("priv/artifacts/bridge.js is not UTF-8"),
      )
      memo.put_for(cache, "bridge", source, for: daemon_lifetime_ms)
      Ok(source)
    }
  }
}

/// Longer than any daemon runs, so the bridge read stays for its lifetime.
const daemon_lifetime_ms = 3_153_600_000_000

/// What each operation may send: a page's whole storage, one failure, or
/// nothing much.
pub fn admission(
  path: List(String),
  method: http.Method,
) -> extension.Admission {
  let limit = case method, path {
    Post, ["frame", _, _, ".albedo", "state"] -> ledger.state_limit + 4096
    Post, ["frame", _, _, ".albedo", "errors"] -> 16_384
    _, _ -> 65_536
  }
  extension.Admission(extension.DaemonToken, limit)
}

pub fn handle(
  daemon: extension.Daemon,
  path: List(String),
  req: request.Request(BitArray),
  _live: request.Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  api.dispatch(routes(daemon), daemon, path, req)
}

pub fn routes(daemon: extension.Daemon) -> List(api.Route(extension.Daemon)) {
  let _daemon = daemon
  [
    api.Route(
      Get,
      [Lit("items")],
      api.JsonRepresentation,
      api.Query(["limit", "next", "session"]),
      api.EmptyBody,
      gallery,
    ),
    api.Route(
      Get,
      [Lit("items"), Param],
      api.JsonRepresentation,
      api.Query([]),
      api.EmptyBody,
      handle_get_item,
    ),
    api.Route(
      Delete,
      [Lit("items"), Param],
      api.JsonRepresentation,
      api.Query([]),
      api.EmptyBody,
      handle_delete_item,
    ),
    api.Route(
      Post,
      [Lit("frame"), Param, Param, Lit(".albedo"), Lit("state")],
      api.AnyRepresentation,
      api.Query([]),
      api.RawBody,
      handle_save_state,
    ),
    api.Route(
      Post,
      [Lit("frame"), Param, Param, Lit(".albedo"), Lit("errors")],
      api.AnyRepresentation,
      api.Query([]),
      api.RawBody,
      handle_report_error,
    ),
    api.Route(
      Get,
      [Lit("frame"), Param, Param, Lit(".albedo"), Lit("version")],
      api.AnyRepresentation,
      api.Query(["after"]),
      api.EmptyBody,
      handle_frame_version,
    ),
    // A frame answers HEAD as it answers GET. The server drops the body and
    // keeps the GET's headers, its content-length too.
    api.Route(
      Head,
      [Lit("frame"), Param, Param, Lit(".albedo"), Lit("version")],
      api.AnyRepresentation,
      api.Query(["after"]),
      api.EmptyBody,
      handle_frame_version,
    ),
    api.Route(
      Get,
      [Lit("frame"), Param, Param, Lit(".albedo"), Lit("file")],
      api.AnyRepresentation,
      api.Query(["name"]),
      api.EmptyBody,
      handle_frame_file,
    ),
    api.Route(
      Head,
      [Lit("frame"), Param, Param, Lit(".albedo"), Lit("file")],
      api.AnyRepresentation,
      api.Query(["name"]),
      api.EmptyBody,
      handle_frame_file,
    ),
    api.Route(
      Get,
      [Lit("frame"), Param, Param, Rest],
      api.AnyRepresentation,
      api.IgnoredQuery,
      api.EmptyBody,
      handle_frame_asset,
    ),
    api.Route(
      Head,
      [Lit("frame"), Param, Param, Rest],
      api.AnyRepresentation,
      api.IgnoredQuery,
      api.EmptyBody,
      handle_frame_asset,
    ),
  ]
}

fn failure(error: ledger.Error) -> api.Failure {
  case error {
    ledger.Invalid(detail) -> api.invalid(detail)
    ledger.NotFound -> not_found()
    ledger.Storage(detail) -> api.Failure(503, "storage_failed", detail)
  }
}

fn not_found() -> api.Failure {
  api.Failure(404, "not_found", "no such artifact")
}

fn emit_invalidation(
  daemon: extension.Daemon,
  id: String,
  session: String,
) -> Nil {
  daemon.invalidate(
    ["/extensions/artifacts/items/" <> id, "/extensions/artifacts/items"],
    [session],
    True,
  )
}

fn handle_get_item(
  daemon: extension.Daemon,
  _req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use id <- result.try(case matched.params {
    [id] -> identifier(id)
    _ -> Error(not_found())
  })
  use artifact <- result.try(
    ledger.get(daemon.storage, id) |> result.map_error(failure),
  )
  use history <- result.try(
    ledger.history(daemon.storage, id) |> result.map_error(failure),
  )
  use labels <- result.try(
    ledger.sessions(daemon.storage, [artifact.session])
    |> result.map_error(failure),
  )
  Ok(api.reply(
    200,
    json.object(
      list.append(fields(artifact, labels), [
        #("history", json.array(history, version_json)),
      ]),
    ),
  ))
}

fn handle_delete_item(
  daemon: extension.Daemon,
  _req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use id <- result.try(case matched.params {
    [id] -> identifier(id)
    _ -> Error(not_found())
  })
  use artifact <- result.try(
    ledger.get(daemon.storage, id) |> result.map_error(failure),
  )
  use _ <- result.try(
    ledger.delete(daemon.storage, id) |> result.map_error(failure),
  )
  waiting.changed(id)
  emit_invalidation(daemon, id, artifact.session)
  Ok(api.no_content())
}

fn handle_save_state(
  daemon: extension.Daemon,
  req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use #(capability, version) <- result.try(case matched.params {
    [capability, version] -> Ok(#(capability, version))
    _ -> Error(not_found())
  })
  use #(artifact, _) <- result.try(framed(daemon, capability, version))
  use _ <- result.try(require_text_or_json_content_type(req))
  use raw <- result.try(api.strict_json_bytes(req.body))
  use state <- result.try(
    decode.run(raw, decode.dict(decode.string, decode.string))
    |> result.replace_error(api.invalid("state is a JSON object of strings")),
  )
  use _ <- result.try(
    ledger.set_state(daemon.storage, artifact.id, state)
    |> result.map_error(failure),
  )
  emit_invalidation(daemon, artifact.id, artifact.session)
  Ok(api.no_content())
}

fn handle_report_error(
  daemon: extension.Daemon,
  req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use #(capability, version) <- result.try(case matched.params {
    [capability, version] -> Ok(#(capability, version))
    _ -> Error(not_found())
  })
  use #(artifact, found) <- result.try(framed(daemon, capability, version))
  use _ <- result.try(require_text_or_json_content_type(req))
  use raw <- result.try(api.strict_json_bytes(req.body))
  use reported <- result.try(api.body_from(
    raw,
    ["message", "source", "line", "column", "stack"],
    reported_decoder(found.version),
  ))
  use _ <- result.try(
    ledger.record_failure(
      daemon.storage,
      artifact.id,
      ledger_sql.FailuresRow(..reported, at: albedo_clock.system_ms()),
    )
    |> result.map_error(failure),
  )
  emit_invalidation(daemon, artifact.id, artifact.session)
  Ok(api.no_content())
}

fn handle_frame_version(
  daemon: extension.Daemon,
  _req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use #(capability, version) <- result.try(case matched.params {
    [capability, version] -> Ok(#(capability, version))
    _ -> Error(not_found())
  })
  use #(artifact, _) <- result.try(framed(daemon, capability, version))
  use after <- result.try(api.integer_parameter(
    matched.query,
    "after",
    0,
    1_000_000_000,
  ))
  use newest <- result.try(newer(daemon, artifact.id, artifact.version, after))
  Ok(
    api.reply(200, json.object([#("version", json.int(newest))]))
    |> response.set_header("cache-control", "no-store"),
  )
}

// A file whose name holds `#`, `?`, or `%`, which a paired browser cannot
// put in a path (extensions/artifacts/README.md): `.albedo/file?name=`, with the
// name taken exactly as given.
fn handle_frame_file(
  daemon: extension.Daemon,
  req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use #(capability, version) <- result.try(case matched.params {
    [capability, version] -> Ok(#(capability, version))
    _ -> Error(not_found())
  })
  use #(artifact, found) <- result.try(framed(daemon, capability, version))
  use name <- result.try(case matched.query {
    [#("name", name)] -> Ok(name)
    _ -> Error(api.invalid("a file selector takes one name"))
  })
  use <- bool.lazy_guard(!ledger.valid_path(name), fn() { Error(no_file(name)) })
  file(daemon, req, artifact, found, version == "latest", name)
}

fn handle_frame_asset(
  daemon: extension.Daemon,
  req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use #(capability, version, raw_rest) <- result.try(case matched.params {
    [capability, version, raw_rest] -> Ok(#(capability, version, raw_rest))
    _ -> Error(not_found())
  })
  use #(artifact, found) <- result.try(framed(daemon, capability, version))
  let following = version == "latest"
  // A page asks for `my%20photo.png`; the manifest names `my photo.png`.
  let path = case raw_rest {
    "" -> ""
    _ ->
      string.split(raw_rest, "/")
      |> list.map(fn(segment) {
        uri.percent_decode(segment) |> result.unwrap(segment)
      })
      |> string.join("/")
  }
  // A page's relative paths resolve against the folder in its address:
  // a bare version would put them outside it, and an entry in a folder
  // needs that folder.
  use <- bool.lazy_guard(path == "" && !string.ends_with(req.path, "/"), fn() {
    Ok(redirect(version <> "/"))
  })
  use <- bool.lazy_guard(path == "" && string.contains(found.entry, "/"), fn() {
    Ok(redirect(frame.encoded_path(found.entry)))
  })
  let path = case path, string.ends_with(req.path, "/") {
    "", _ -> found.entry
    // Segments drop the trailing slash that asks for a folder's index.
    _, True -> path <> "/"
    _, False -> path
  }
  file(daemon, req, artifact, found, following, path)
}

fn no_file(path: String) -> api.Failure {
  api.Failure(
    404,
    "not_found",
    "this artifact has no " <> scalars.take(path, 200),
  )
}

/// The response for one file of a version: the page with its bridge, or the
/// file as stored.
fn file(
  daemon: extension.Daemon,
  req: request.Request(BitArray),
  artifact: ledger.Artifact,
  found: ledger.Version,
  following: Bool,
  path: String,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use file <- result.try(
    frame.resolve(found.files, path) |> result.replace_error(no_file(path)),
  )
  let etag = "\"" <> file.hash <> "\""
  case frame.is_html(file.path) {
    False -> {
      let cache = case following {
        // `latest/` names another version's file after the next update.
        True -> "no-cache"
        // A version's files never change, so they keep for good.
        False -> "private, max-age=31536000, immutable"
      }
      let fresh = request.get_header(req, "if-none-match") == Ok(etag)
      use <- bool.lazy_guard(fresh, fn() {
        Ok(
          response.new(304)
          |> response.set_header("cache-control", cache)
          |> response.set_header("etag", etag)
          |> response.set_body(mist.Bytes(bytes_tree.new())),
        )
      })
      use data <- result.try(
        ledger.data(daemon.storage, file.hash) |> result.map_error(failure),
      )
      Ok(
        response.new(200)
        |> response.set_header("content-type", frame.content_type(file.path))
        |> response.set_header("cache-control", cache)
        |> response.set_header("etag", etag)
        |> response.set_body(mist.Bytes(bytes_tree.from_bit_array(data))),
      )
    }
    True -> {
      use data <- result.try(
        ledger.data(daemon.storage, file.hash) |> result.map_error(failure),
      )
      use source <- result.try(
        bridge() |> result.map_error(api.Failure(503, "bridge_missing", _)),
      )
      use state <- result.try(
        ledger.state(daemon.storage, artifact.id)
        |> result.map_error(failure),
      )
      let page =
        frame.inject(data, source, artifact, found.version, following, state)
      Ok(
        response.new(200)
        |> response.set_header("content-type", frame.content_type(file.path))
        // The page carries its saved storage, which changes.
        |> response.set_header("cache-control", "no-store")
        |> response.set_body(mist.Bytes(bytes_tree.from_bit_array(page))),
      )
    }
  }
}

// Relative to the request, so it holds behind `albedo web`'s `/frame/` too.
fn redirect(location: String) -> response.Response(mist.ResponseData) {
  response.new(302)
  |> response.set_header("location", location)
  |> response.set_header("cache-control", "no-store")
  |> response.set_body(mist.Bytes(bytes_tree.new()))
}

// The latest version once it passes `after`: a tab open on `latest/` holds
// this open until the agent updates the page, or 25 s pass.
fn newer(
  daemon: extension.Daemon,
  id: String,
  latest: Int,
  after: Int,
) -> Result(Int, api.Failure) {
  use <- bool.guard(latest > after, Ok(latest))
  let read = fn() {
    ledger.latest(daemon.storage, id) |> result.map_error(failure)
  }
  let listening = waiting.listen(id)
  case read() {
    Ok(latest) if latest <= after -> {
      waiting.wait(listening, 25_000)
      read()
    }
    settled -> {
      waiting.close(listening)
      settled
    }
  }
}

/// A page's bridge posts a string, which a browser labels `text/plain`. A
/// paired frame loaded before its transport labelled what it forwards sends
/// no type at all, so a missing type reads as text too.
fn require_text_or_json_content_type(
  req: request.Request(BitArray),
) -> Result(Nil, api.Failure) {
  case request.get_header(req, "content-type") {
    Ok(content_type) ->
      case
        string.split(content_type, ";")
        |> list.first
        |> result.map(fn(value) { string.lowercase(string.trim(value)) })
      {
        Ok("application/json") | Ok("text/plain") -> Ok(Nil)
        _ ->
          Error(api.Failure(
            415,
            "unsupported_media_type",
            "unsupported request media type",
          ))
      }
    Error(_) -> Ok(Nil)
  }
}

fn identifier(id: String) -> Result(String, api.Failure) {
  use <- bool.guard(when: ledger.valid_id(id), return: Ok(id))
  Error(not_found())
}

// `{id}.{key}` and a version number or `latest`; anything wrong is the same
// 404, so a frame path says nothing about artifacts it cannot open.
fn framed(
  daemon: extension.Daemon,
  capability: String,
  version: String,
) -> Result(#(ledger.Artifact, ledger.Version), api.Failure) {
  let number = case version {
    "latest" -> Ok(None)
    _ ->
      case int.parse(version) {
        Ok(n) if n > 0 && n <= 9_223_372_036_854_775_807 -> Ok(Some(n))
        _ -> Error(Nil)
      }
  }
  case string.split_once(capability, "."), number {
    Ok(#(id, key)), Ok(version) ->
      case ledger.valid_id(id) {
        True ->
          ledger.framed(daemon.storage, id, key, version)
          |> result.replace_error(not_found())
        False -> Error(not_found())
      }
    _, _ -> Error(not_found())
  }
}

fn reported_decoder(version: Int) -> decode.Decoder(ledger.Failure) {
  use message <- decode.field("message", decode.string)
  use source <- decode.optional_field("source", "", decode.string)
  use line <- decode.optional_field("line", 0, decode.int)
  use column <- decode.optional_field("column", 0, decode.int)
  use stack <- decode.optional_field("stack", "", decode.string)
  case string.trim(message) {
    "" ->
      decode.failure(
        ledger_sql.FailuresRow(version, 0, "", "", 0, 0, ""),
        "message",
      )
    _ ->
      decode.success(ledger_sql.FailuresRow(
        version:,
        at: 0,
        message: scalars.take(message, 4000),
        source: scalars.take(source, 2000),
        line: int.max(line, 0),
        column: int.max(column, 0),
        stack: scalars.take(stack, 8000),
      ))
  }
}

fn gallery(
  daemon: extension.Daemon,
  _req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use limit <- result.try(api.limit_parameter(matched.query, 50, 200))
  use token <- result.try(api.page_cursor(
    daemon.home,
    matched.query,
    "artifacts",
  ))
  use after <- result.try(case token {
    None -> Ok(None)
    Some(state) -> cursor(state) |> result.map(Some)
  })
  let session = list.key_find(matched.query, "session") |> option.from_result
  use items <- result.try(
    ledger.page(daemon.storage, after, limit, session)
    |> result.map_error(failure),
  )
  use labels <- result.try(
    ledger.sessions(
      daemon.storage,
      items |> list.map(fn(item) { item.session }) |> list.unique,
    )
    |> result.map_error(failure),
  )
  let next =
    api.next_page(
      daemon.home,
      "artifacts",
      list.length(items) == limit,
      list.last(items)
        |> result.map(fn(item) {
          int.to_string(item.updated_at) <> ":" <> item.id
        }),
    )
  Ok(api.reply(
    200,
    json.object([
      #(
        "items",
        json.array(items, fn(item) { json.object(fields(item, labels)) }),
      ),
      #("next", next),
    ]),
  ))
}

fn cursor(state: String) -> Result(#(Int, String), api.Failure) {
  case string.split_once(state, ":") {
    Ok(#(at, id)) ->
      int.parse(at)
      |> result.map(fn(at) { #(at, id) })
      |> result.replace_error(api.page_failure(api.ContinuationInvalid))
    Error(_) -> Error(api.page_failure(api.ContinuationInvalid))
  }
}

fn fields(
  artifact: ledger.Artifact,
  labels: dict.Dict(String, Option(String)),
) -> List(#(String, json.Json)) {
  let #(name, deleted) = case dict.get(labels, artifact.session) {
    Ok(label) -> #(label, False)
    Error(_) -> #(None, True)
  }
  [
    #("id", json.string(artifact.id)),
    #("key", json.string(artifact.key)),
    #("title", json.string(artifact.title)),
    #("version", json.int(artifact.version)),
    #("versions", json.int(artifact.versions)),
    #("entry", json.string(artifact.entry)),
    #("session_id", json.string(artifact.session)),
    #("session_name", json.nullable(name, json.string)),
    #("session_deleted", json.bool(deleted)),
    #("workspace", json.string(artifact.workspace)),
    #("created_at", json.int(artifact.created_at)),
    #("updated_at", json.int(artifact.updated_at)),
    #("bytes", json.int(artifact.bytes)),
  ]
}

fn version_json(version: ledger.Version) -> json.Json {
  json.object([
    #("version", json.int(version.version)),
    #("entry", json.string(version.entry)),
    #("created_at", json.int(version.created_at)),
    #("cell_id", json.nullable(version.cell, json.string)),
    #(
      "files",
      json.array(version.files, fn(file) {
        json.object([
          #("path", json.string(file.path)),
          #("size", json.int(file.size)),
        ])
      }),
    ),
    #("bytes", json.int(version.bytes)),
  ])
}
