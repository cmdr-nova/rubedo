//// The extension-facing HTTP API contract: problem failures, bounded JSON
//// replies, strict request decoding, content negotiation, validators, and
//// paging tokens. The daemon's HTTP adapter and extension services share
//// these definitions so both follow the same wire conventions.

import albedo/harness/ssh
import albedo/text_scalars
import gleam/bit_array
import gleam/bytes_tree
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/http.{Patch}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/string_tree
import gleam/uri
import mist

/// Canonical cached host facts, shared by core and extension resources.
pub fn host(observation: ssh.Observation) -> json.Json {
  json.object([
    #("target", json.string(observation.target)),
    #("state", json.string(observation.state)),
    #("step", json.nullable(observation.step, json.string)),
    #("detail", json.nullable(observation.detail, reason(observation.state, _))),
    #("observed_at", json.null()),
    #(
      "os",
      json.nullable(
        option.map(observation.host, fn(host) { host.os }),
        json.string,
      ),
    ),
    #(
      "architecture",
      json.nullable(
        option.map(observation.host, fn(host) { host.arch }),
        json.string,
      ),
    ),
    #(
      "home",
      json.nullable(
        option.map(observation.host, fn(host) { host.home }),
        json.string,
      ),
    ),
    #("authentication", case observation.control {
      Some(control) ->
        json.object([
          #(
            "instructions",
            json.string(
              "Authenticate this SSH target in a terminal, then start a new probe.",
            ),
          ),
          #("ssh_target", json.string(observation.target)),
          #("control_path", json.string(control)),
        ])
      None -> json.null()
    }),
  ])
}

pub const response_limit = 1_048_576

pub type Failure {
  Failure(status: Int, code: String, detail: String)
}

pub fn problem(failure: Failure) -> json.Json {
  json.object(problem_fields(failure))
}

/// The problem members, for a decision body that extends them.
pub fn problem_fields(failure: Failure) -> List(#(String, json.Json)) {
  [
    #("type", json.string("about:blank")),
    #("title", json.string(failure.code)),
    #("status", json.int(failure.status)),
    #("detail", json.string(failure.detail)),
    #("code", json.string(failure.code)),
  ]
}

pub fn fail(failure: Failure) -> response.Response(mist.ResponseData) {
  reply(failure.status, problem(failure))
  |> response.set_header("content-type", "application/problem+json")
}

pub fn reply(
  status: Int,
  value: json.Json,
) -> response.Response(mist.ResponseData) {
  let encoded = json.to_string_tree(value)
  bounded(
    status,
    string_tree.byte_size(encoded),
    bytes_tree.from_string_tree(encoded),
  )
}

pub fn raw(
  status: Int,
  encoded: String,
) -> response.Response(mist.ResponseData) {
  bounded(status, string.byte_size(encoded), bytes_tree.from_string(encoded))
}

fn bounded(
  status: Int,
  size: Int,
  body: bytes_tree.BytesTree,
) -> response.Response(mist.ResponseData) {
  case size > response_limit {
    True ->
      fail(Failure(
        503,
        "response_limit",
        "response exceeds its encoded byte limit",
      ))
    False ->
      response.new(status)
      |> response.set_header("content-type", "application/json")
      |> response.set_header("cache-control", "no-store")
      |> response.set_body(mist.Bytes(body))
  }
}

/// The encoded byte length of `value`, counted without flattening it.
pub fn encoded_size(value: json.Json) -> Int {
  string_tree.byte_size(json.to_string_tree(value))
}

pub fn invalid(detail: String) -> Failure {
  Failure(400, "invalid_request", detail)
}

pub fn reason(code: String, detail: String) -> json.Json {
  json.object([
    #("code", json.string(code)),
    #("detail", json.string(scalar_prefix(detail, 4096))),
  ])
}

@external(erlang, "albedo_sdk_http_api", "parse")
fn strict_json(bytes: BitArray) -> Result(Dynamic, String)

@external(erlang, "albedo_sdk_http_api", "encode")
pub fn encode_dynamic(value: Dynamic) -> String

@external(erlang, "albedo_sdk_http_api", "encode")
pub fn dynamic_json(value: Dynamic) -> json.Json

@external(erlang, "albedo_sdk_http_api", "timestamp")
pub fn timestamp(milliseconds: Int) -> String

/// The strong validator for an encoded representation: its quoted SHA-256.
@external(erlang, "albedo_sdk_http_api", "etag")
pub fn etag(encoded: String) -> String

/// Accept a client-chosen UUIDv7 resource identity within the clock window.
/// Errors are `operation_invalid`, `operation_future`, or `operation_expired`.
@external(erlang, "albedo_sdk_http_api", "validate_id")
pub fn validate_id(id: String, now: Int) -> Result(Nil, String)

pub fn resource(url: String, etag: String, value: json.Json) -> json.Json {
  json.object([
    #("url", json.string(url)),
    #("etag", json.string(etag)),
    #("value", value),
  ])
}

/// Quoted ID/revision validator for a trusted namespace, without hashing.
pub fn revision_etag(namespace: String, id: Int, revision: Int) -> String {
  "\""
  <> namespace
  <> "-"
  <> int.to_string(id)
  <> "-"
  <> int.to_string(revision)
  <> "\""
}

pub type Notification {
  NotRequested
  Queued
  Failed(detail: String)
}

pub fn notification(status: Notification) -> json.Json {
  let #(state, code, detail) = case status {
    NotRequested -> #("not_requested", json.null(), json.null())
    Queued -> #("queued", json.null(), json.null())
    Failed(detail) -> #(
      "failed",
      json.string("notification_failed"),
      json.string(detail),
    )
  }
  json.object([
    #("state", json.string(state)),
    #("code", code),
    #("detail", detail),
  ])
}

@external(erlang, "albedo_sdk_http_api", "page_token")
pub fn page_token(secret: String, binding: String, state: String) -> String

@external(erlang, "albedo_sdk_http_api", "page_state")
pub fn page_state(
  secret: String,
  binding: String,
  token: String,
) -> Result(String, String)

@external(erlang, "albedo_sdk_http_api", "content_slice")
pub fn content_slice(
  text: String,
  offset: Int,
  limit: Int,
) -> Result(#(String, Int, Bool), String)

pub fn content_preview(text: String, limit: Int) -> String {
  content_slice(text, 0, limit)
  |> result.map(fn(slice) { slice.0 })
  |> result.unwrap("")
}

/// Retain each native item alongside the JSON used to measure its size.
pub fn bounded_items(
  items: List(item),
  budget: Int,
  overhead: Int,
  encode: fn(item) -> json.Json,
) -> List(#(item, json.Json)) {
  bounded_prefix(
    items,
    budget,
    fn(item) {
      let value = encode(item)
      Ok(#(value, encoded_size(value) + overhead))
    },
    [],
  )
  |> result.unwrap([])
}

/// Keep the longest prefix whose measured sizes fit `budget`. A measurement
/// error stops traversal and becomes the result.
pub fn bounded_prefix(
  items: List(item),
  budget: Int,
  measure: fn(item) -> Result(#(json.Json, Int), Failure),
  kept: List(#(item, json.Json)),
) -> Result(List(#(item, json.Json)), Failure) {
  case items {
    [] -> Ok(list.reverse(kept))
    [item, ..rest] -> {
      use #(encoded, size) <- result.try(measure(item))
      case size > budget {
        True -> Ok(list.reverse(kept))
        False ->
          bounded_prefix(rest, budget - size, measure, [
            #(item, encoded),
            ..kept
          ])
      }
    }
  }
}

pub fn next_page(
  home: String,
  binding: String,
  has_more: Bool,
  last_state: Result(String, Nil),
) -> json.Json {
  case has_more, last_state {
    True, Ok(state) -> json.string(page_token(home, binding, state))
    _, _ -> json.null()
  }
}

pub fn json_value(encoded: String) -> Result(json.Json, Failure) {
  use value <- result.try(
    strict_json(bit_array.from_string(encoded))
    |> result.map_error(invalid),
  )
  Ok(dynamic_json(value))
}

pub fn fields(encoded: String) -> Result(List(#(String, json.Json)), Failure) {
  use value <- result.try(
    strict_json(bit_array.from_string(encoded)) |> result.map_error(invalid),
  )
  decode.run(value, decode.dict(decode.string, decode.dynamic))
  |> result.map_error(fn(_) { invalid("expected a JSON object") })
  |> result.map(fn(fields) {
    dict.to_list(fields)
    |> list.map(fn(field) { #(field.0, dynamic_json(field.1)) })
  })
}

pub fn object_fields(
  value: Dynamic,
  allowed: List(String),
) -> Result(Nil, Failure) {
  use fields <- result.try(
    decode.run(value, decode.dict(decode.string, decode.dynamic))
    |> result.replace_error(invalid("request must be a JSON object")),
  )
  case dict.keys(fields) |> list.all(list.contains(allowed, _)) {
    True -> Ok(Nil)
    False -> Error(invalid("request contains an unknown field"))
  }
}

pub fn object(
  allowed: List(String),
  decoder: decode.Decoder(a),
) -> decode.Decoder(a) {
  use raw <- decode.then(decode.dynamic)
  case object_fields(raw, allowed) {
    Ok(_) -> decoder
    Error(_) ->
      decode.then(decoder, fn(value) {
        decode.failure(value, "object without unknown fields")
      })
  }
}

pub fn bounded_string(maximum: Int, nonempty: Bool) -> decode.Decoder(String) {
  use value <- decode.then(decode.string)
  case
    scalar_prefix(value, maximum) == value
    && { !nonempty || string.trim(value) != "" }
  {
    True -> decode.success(value)
    False -> decode.failure(value, "bounded string")
  }
}

pub fn body(
  req: request.Request(BitArray),
  allowed: List(String),
  decoder: decode.Decoder(value),
) -> Result(value, Failure) {
  use value <- result.try(json_body(req))
  use _ <- result.try(object_fields(value, allowed))
  decode.run(value, decoder)
  |> result.replace_error(invalid("request fields have invalid values"))
}

/// Read JSON with strict syntax and duplicate-key checks, leaving field policy to the caller.
pub fn json_body(req: request.Request(BitArray)) -> Result(Dynamic, Failure) {
  let expected = case req.method {
    Patch -> "application/merge-patch+json"
    _ -> "application/json"
  }
  use _ <- result.try(case request.get_header(req, "content-type") {
    Ok(content_type) ->
      case
        string.split(content_type, ";")
        |> list.first
        |> result.map(fn(value) { string.lowercase(string.trim(value)) })
      {
        Ok(media_type) if media_type == expected -> Ok(Nil)
        _ ->
          Error(Failure(
            415,
            "unsupported_media_type",
            "unsupported request media type",
          ))
      }
    Error(_) ->
      Error(Failure(
        415,
        "unsupported_media_type",
        "a JSON content type is required",
      ))
  })
  strict_json(req.body) |> result.map_error(invalid)
}

/// Decode a request object, rejecting duplicate and unknown fields.
pub fn decode_json(
  bytes: BitArray,
  allowed: List(String),
  decoder: decode.Decoder(value),
) -> Result(value, Failure) {
  use value <- result.try(strict_json(bytes) |> result.map_error(invalid))
  use _ <- result.try(object_fields(value, allowed))
  decode.run(value, decoder)
  |> result.replace_error(invalid("request fields have invalid values"))
}

pub fn empty_body(req: request.Request(BitArray)) -> Result(Nil, Failure) {
  case bit_array.byte_size(req.body) {
    0 -> Ok(Nil)
    _ -> body(req, [], decode.success(Nil))
  }
}

pub fn parameters(
  req: request.Request(a),
  allowed: List(String),
) -> Result(List(#(String, String)), Failure) {
  use fields <- result.try(
    uri.parse_query(option.unwrap(req.query, ""))
    |> result.replace_error(invalid("query is malformed")),
  )
  let keys = list.map(fields, fn(field) { field.0 })
  case
    list.all(keys, list.contains(allowed, _))
    && list.length(keys) == dict.size(dict.from_list(fields))
  {
    True -> Ok(fields)
    False -> Error(invalid("query contains an unknown or repeated parameter"))
  }
}

pub fn integer_parameter(
  fields: List(#(String, String)),
  key: String,
  default: Int,
  maximum: Int,
) -> Result(Int, Failure) {
  case list.key_find(fields, key) {
    Error(_) -> Ok(default)
    Ok(value) ->
      case int.parse(value) {
        Ok(number) if number >= 0 && number <= maximum -> Ok(number)
        _ -> Error(invalid("query integer is outside its allowed range"))
      }
  }
}

pub fn require_match(
  req: request.Request(a),
  current: String,
) -> Result(Nil, Failure) {
  case request.get_header(req, "if-match") {
    Error(_) ->
      Error(Failure(428, "precondition_required", "If-Match is required"))
    Ok(observed) if observed == current -> Ok(Nil)
    Ok(_) ->
      Error(Failure(
        412,
        "precondition_failed",
        "the observed resource has changed",
      ))
  }
}

pub fn require_creation(req: request.Request(a)) -> Result(Nil, Failure) {
  case request.get_header(req, "if-none-match") {
    Ok("*") -> Ok(Nil)
    Error(_) ->
      Error(Failure(
        428,
        "precondition_required",
        "If-None-Match: * is required",
      ))
    Ok(_) -> Error(invalid("creation requires If-None-Match: *"))
  }
}

@external(erlang, "albedo_sdk_http_api", "accept")
fn negotiate_accept(header: String, live: Bool) -> Result(Bool, String)

pub fn accepts_json(req: request.Request(a)) -> Result(Nil, Failure) {
  negotiate(req, False) |> result.replace(Nil)
}

pub fn wants_events(req: request.Request(a)) -> Result(Bool, Failure) {
  negotiate(req, True)
}

fn negotiate(req: request.Request(a), live: Bool) -> Result(Bool, Failure) {
  case request.get_header(req, "accept") {
    Error(_) -> Ok(False)
    Ok(header) ->
      negotiate_accept(header, live)
      |> result.map_error(fn(detail) { Failure(406, "not_acceptable", detail) })
  }
}

pub fn scalar_prefix(text: String, limit: Int) -> String {
  text_scalars.take(text, limit)
}
