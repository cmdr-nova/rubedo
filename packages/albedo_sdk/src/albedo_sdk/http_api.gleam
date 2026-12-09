//// The extension-facing HTTP API contract: problem failures, bounded JSON
//// replies, strict request decoding, which representations a route offers,
//// preconditions, revision validators, and paging tokens. The daemon's HTTP
//// adapter and extension services share these definitions so both follow
//// the same wire conventions. `albedo_web` reads Accept headers and makes
//// content validators, and `albedo_clock.format_rfc3339` writes timestamps.

import albedo_bytes
import albedo_bytes/scalars
import albedo_clock
import albedo_json
import albedo_sdk/hosts
import albedo_web/accept
import albedo_web/etag
import gleam/bit_array
import gleam/bool
import gleam/bytes_tree
import gleam/crypto
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/http.{Patch}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string
import gleam/string_tree
import gleam/uri
import mist

/// Canonical cached host facts, shared by core and extension resources.
pub fn host(observation: hosts.Observation) -> json.Json {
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
  bounded(
    status,
    string.code_unit_size(encoded),
    bytes_tree.from_string(encoded),
  )
}

/// A 204 reply with an empty body that no cache keeps.
pub fn no_content() -> response.Response(mist.ResponseData) {
  response.new(204)
  |> response.set_header("cache-control", "no-store")
  |> response.set_body(mist.Bytes(bytes_tree.new()))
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

/// The one JSON value in `bytes`, refusing duplicate keys and trailing
/// content, with the detail an `invalid` failure reports.
fn strict_json(bytes: BitArray) -> Result(Dynamic, String) {
  albedo_json.decode(bytes)
  |> result.map_error(fn(error) {
    case error {
      albedo_json.DuplicateKey -> "JSON contains a duplicate key"
      albedo_json.TrailingContent -> "JSON has trailing content"
      albedo_json.Invalid -> "request is not valid JSON"
    }
  })
}

/// Why a client-chosen resource id is refused.
pub type IdentityFailure {
  /// Not a lowercase UUIDv7.
  IdentityInvalid
  /// Created more than five minutes ahead of the daemon's albedo_clock.
  IdentityFuture
  /// Created more than seven days before the daemon's albedo_clock.
  IdentityExpired
}

/// Accept a client-chosen UUIDv7 resource identity within the clock window.
pub fn validate_id(id: String, now: Int) -> Result(Nil, IdentityFailure) {
  case uuid_v7_timestamp(bit_array.from_string(id)) {
    Error(Nil) -> Error(IdentityInvalid)
    Ok(timestamp) if timestamp > now + 300_000 -> Error(IdentityFuture)
    Ok(timestamp) if timestamp < now - 604_800_000 -> Error(IdentityExpired)
    Ok(_) -> Ok(Nil)
  }
}

/// The 48-bit millisecond timestamp of a lowercase UUIDv7. Like the `$` of
/// the regular expression this replaced, one final newline is allowed.
fn uuid_v7_timestamp(id: BitArray) -> Result(Int, Nil) {
  case id {
    <<
      first:bytes-size(8),
      "-":utf8,
      second:bytes-size(4),
      "-7":utf8,
      third:bytes-size(3),
      "-":utf8,
      variant,
      fourth:bytes-size(3),
      "-":utf8,
      fifth:bytes-size(12),
      end:bytes,
    >>
      if variant == 0x38 || variant == 0x39 || variant == 0x61 || variant == 0x62
    ->
      case
        { end == <<>> || end == <<"\n":utf8>> }
        && list.all([first, second, third, fourth, fifth], lower_hex)
      {
        True ->
          bit_array.append(first, second)
          |> bit_array.to_string
          |> result.try(int.base_parse(_, 16))
        False -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

fn lower_hex(bytes: BitArray) -> Bool {
  case bytes {
    <<>> -> True
    <<byte, rest:bytes>> ->
      { { byte >= 0x30 && byte <= 0x39 } || { byte >= 0x61 && byte <= 0x66 } }
      && lower_hex(rest)
    _ -> False
  }
}

pub fn resource(url: String, etag: String, value: json.Json) -> json.Json {
  json.object([
    #("url", json.string(url)),
    #("etag", json.string(etag)),
    #("value", value),
  ])
}

/// Quoted ID/revision validator for a trusted namespace, without hashing.
pub fn revision_etag(namespace: String, id: Int, revision: Int) -> String {
  revision_etag_key(namespace, int.to_string(id), revision)
}

/// Quoted string-ID/revision validator for a trusted namespace, without hashing.
pub fn revision_etag_key(
  namespace: String,
  id: String,
  revision: Int,
) -> String {
  "\"" <> namespace <> "-" <> id <> "-" <> int.to_string(revision) <> "\""
}

/// The strong validator for a representation: its quoted SHA-256, so any
/// change to `value` is a new ETag. Pass the representation without its own
/// `etag` field.
pub fn content_etag(value: json.Json) -> String {
  etag.strong(json.to_string(value))
}

/// Encode a JSON reply with an `etag` header.
pub fn reply_with_etag(
  status: Int,
  etag: String,
  value: json.Json,
) -> response.Response(mist.ResponseData) {
  reply(status, value)
  |> response.set_header("etag", etag)
}

/// Encode a `201 Created` JSON reply with a `location` header. A mutation
/// envelope carries its resource's validator in the body, so it sends no
/// `etag` header.
pub fn created(
  location: String,
  value: json.Json,
) -> response.Response(mist.ResponseData) {
  reply(201, value)
  |> response.set_header("location", location)
}

/// Encode a `201 Created` JSON reply with `location` and `etag` headers, for
/// a created resource whose representation is the body itself.
pub fn created_with_etag(
  location: String,
  etag: String,
  value: json.Json,
) -> response.Response(mist.ResponseData) {
  created(location, value)
  |> response.set_header("etag", etag)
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

/// A continuation token carrying only bounded projection state,
/// authenticated against its resource and query by `binding`. It expires
/// after 15 minutes. No storage identifiers are accepted as cursors.
pub fn page_token(secret: String, binding: String, state: String) -> String {
  let payload =
    json.object([
      #("binding", json.string(binding)),
      #("expires", json.int(albedo_clock.system_ms() + 900_000)),
      #("state", json.string(state)),
    ])
    |> json.to_string
  let encoded =
    bit_array.base64_url_encode(bit_array.from_string(payload), False)
  let mac = token_mac(secret, encoded)
  encoded <> "." <> bit_array.base64_url_encode(mac, False)
}

/// Why a continuation token carries no state: it lapsed, or it is not one this
/// resource and query issued.
pub type PageStateError {
  ContinuationExpired
  ContinuationInvalid
}

/// The spelling of `error` where it is shown as a reason.
pub fn page_state_code(error: PageStateError) -> String {
  case error {
    ContinuationExpired -> "continuation_expired"
    ContinuationInvalid -> "invalid_continuation"
  }
}

/// The HTTP failure for a rejected pagination continuation token.
pub fn page_failure(error: PageStateError) -> Failure {
  Failure(400, page_state_code(error), case error {
    ContinuationExpired -> "pagination continuation expired"
    ContinuationInvalid ->
      "pagination continuation does not belong to this resource and query"
  })
}

/// Decode and verify the optional `next` continuation token in `query` for
/// `binding`.
pub fn page_cursor(
  secret: String,
  query: List(#(String, String)),
  binding: String,
) -> Result(Option(String), Failure) {
  case list.key_find(query, "next") {
    Error(_) -> Ok(None)
    Ok(token) ->
      page_state(secret, binding, token)
      |> result.map(Some)
      |> result.map_error(page_failure)
  }
}

/// The state a `page_token` for `binding` carries.
pub fn page_state(
  secret: String,
  binding: String,
  token: String,
) -> Result(String, PageStateError) {
  use #(encoded, signature) <- result.try(
    case string.code_unit_size(token) <= 16_384 {
      True ->
        case string.split(token, ".") {
          [encoded, signature] -> Ok(#(encoded, signature))
          _ -> Error(ContinuationInvalid)
        }
      False -> Error(ContinuationInvalid)
    },
  )
  use mac <- result.try(
    albedo_bytes.base64_url_decode(signature)
    |> result.replace_error(ContinuationInvalid),
  )
  use <- bool.guard(
    !crypto.secure_compare(token_mac(secret, encoded), mac),
    Error(ContinuationInvalid),
  )
  use payload <- result.try(
    albedo_bytes.base64_url_decode(encoded)
    |> result.try(fn(bytes) { strict_json(bytes) |> result.replace_error(Nil) })
    |> result.replace_error(ContinuationInvalid),
  )
  let continuation = {
    use bound <- decode.field("binding", decode.string)
    use state <- decode.field("state", decode.string)
    use expires <- decode.field("expires", decode.int)
    decode.success(#(bound, state, expires))
  }
  case decode.run(payload, continuation) {
    Ok(#(bound, state, expires)) if bound == binding ->
      case expires > albedo_clock.system_ms() {
        True -> Ok(state)
        False -> Error(ContinuationExpired)
      }
    _ -> Error(ContinuationInvalid)
  }
}

fn token_mac(secret: String, encoded: String) -> BitArray {
  crypto.hmac(
    bit_array.from_string(encoded),
    crypto.Sha256,
    bit_array.from_string(secret),
  )
}

/// At most `limit` bytes of `text` from byte `offset`, ending on a UTF-8
/// boundary: the slice, where it ends, and whether that is the end of
/// `text`. `offset` must be the end of `text` or a byte that is not a UTF-8
/// continuation byte, so a slice never starts inside a character. Only bytes
/// are inspected, so `text` may be any binary.
pub fn content_slice(
  text: String,
  offset: Int,
  limit: Int,
) -> Result(#(String, Int, Bool), String) {
  let size = string.code_unit_size(text)
  case
    offset >= 0
    && offset <= size
    && { offset == size || !continuation(byte_at(text, offset)) }
  {
    False -> Error("invalid content offset")
    True -> {
      let end = utf8_end(text, int.min(size, offset + limit), size)
      Ok(#(binary_part(text, offset, end - offset), end, end == size))
    }
  }
}

fn utf8_end(text: String, end: Int, size: Int) -> Int {
  case end == size, end == 0 {
    True, _ -> end
    False, True -> 0
    False, False ->
      case continuation(byte_at(text, end)) {
        True -> utf8_end(text, end - 1, size)
        False -> end
      }
  }
}

/// A UTF-8 continuation byte, `10xxxxxx`.
fn continuation(byte: Int) -> Bool {
  int.bitwise_and(byte, 0xC0) == 0x80
}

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
  Ok(albedo_json.to_json(value))
}

pub fn fields(encoded: String) -> Result(List(#(String, json.Json)), Failure) {
  use value <- result.try(
    strict_json(bit_array.from_string(encoded)) |> result.map_error(invalid),
  )
  decode.run(value, decode.dict(decode.string, decode.dynamic))
  |> result.replace_error(invalid("expected a JSON object"))
  |> result.map(fn(fields) {
    dict.to_list(fields)
    |> list.map(fn(field) { #(field.0, albedo_json.to_json(field.1)) })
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

/// Decode a strict JSON payload from `bytes`, refusing duplicate keys and
/// trailing content.
pub fn strict_json_bytes(bytes: BitArray) -> Result(Dynamic, Failure) {
  strict_json(bytes) |> result.map_error(invalid)
}

/// Validate allowed object keys on a parsed JSON value and decode it.
pub fn body_from(
  raw: Dynamic,
  allowed: List(String),
  decoder: decode.Decoder(value),
) -> Result(value, Failure) {
  use _ <- result.try(object_fields(raw, allowed))
  decode.run(raw, decoder)
  |> result.replace_error(invalid("request fields have invalid values"))
}

/// Decode a required JSON body already parsed by the route matcher.
pub fn matched_body(
  matched: Matched,
  allowed: List(String),
  decoder: decode.Decoder(value),
) -> Result(value, Failure) {
  case matched.body {
    Some(raw) -> body_from(raw, allowed, decoder)
    None -> Error(invalid("request body is required"))
  }
}

pub fn body(
  req: request.Request(BitArray),
  allowed: List(String),
  decoder: decode.Decoder(value),
) -> Result(value, Failure) {
  use value <- result.try(json_body(req))
  body_from(value, allowed, decoder)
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
  strict_json_bytes(req.body)
}

/// Decode a request object, rejecting duplicate and unknown fields.
pub fn decode_json(
  bytes: BitArray,
  allowed: List(String),
  decoder: decode.Decoder(value),
) -> Result(value, Failure) {
  use value <- result.try(strict_json_bytes(bytes))
  body_from(value, allowed, decoder)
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

/// Parse an optional `limit` query parameter within `1..maximum`, returning
/// `default` when omitted.
pub fn limit_parameter(
  fields: List(#(String, String)),
  default: Int,
  maximum: Int,
) -> Result(Int, Failure) {
  case list.key_find(fields, "limit") {
    Error(_) -> Ok(default)
    Ok(value) ->
      case int.parse(value) {
        Ok(number) if number >= 1 && number <= maximum -> Ok(number)
        _ ->
          Error(invalid(
            "limit must be between 1 and " <> int.to_string(maximum),
          ))
      }
  }
}

pub fn require_match(
  req: request.Request(a),
  current: String,
) -> Result(Nil, Failure) {
  use observed <- result.try(if_match(req))
  case observed == current {
    True -> Ok(Nil)
    False ->
      Error(Failure(
        412,
        "precondition_failed",
        "the observed resource has changed",
      ))
  }
}

/// The credentials of the request's `Authorization: Bearer` header. The
/// scheme compares without case and one or more spaces follow it
/// (RFC 9110 section 11.1, RFC 6750 section 2.1).
pub fn bearer(req: request.Request(a)) -> Result(String, Nil) {
  use value <- result.try(request.get_header(req, "authorization"))
  use #(scheme, credentials) <- result.try(string.split_once(value, " "))
  case string.lowercase(scheme), drop_spaces(credentials) {
    "bearer", "" -> Error(Nil)
    "bearer", token -> Ok(token)
    _, _ -> Error(Nil)
  }
}

fn drop_spaces(text: String) -> String {
  case text {
    " " <> rest -> drop_spaces(rest)
    _ -> text
  }
}

/// The ETag a write observed, for a handler that compares it where it reads
/// the resource, as inside the write's transaction; 428 without one.
pub fn if_match(req: request.Request(a)) -> Result(String, Failure) {
  request.get_header(req, "if-match")
  |> result.replace_error(Failure(
    428,
    "precondition_required",
    "If-Match is required",
  ))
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

/// Rank supported representations while respecting a specific q=0
/// exclusion over a less specific wildcard. JSON wins a tie so `*/*` never
/// starts a stream.
fn negotiate_accept(header: String, live: Bool) -> Result(Bool, String) {
  let ranges = case string.code_unit_size(header) <= 8192 {
    True -> accept.parse(header)
    False -> Error(Nil)
  }
  case ranges {
    Error(Nil) -> Error("Invalid Accept header")
    Ok(ranges) -> {
      let json_quality = accept.media_quality(ranges, "application/json")
      let events_quality = case live {
        True -> accept.media_quality(ranges, "text/event-stream")
        False -> 0
      }
      case json_quality, events_quality {
        0, 0 -> Error("Unsupported response media type")
        _, _ -> Ok(events_quality > json_quality)
      }
    }
  }
}

@external(erlang, "binary", "part")
fn binary_part(text: String, start: Int, length: Int) -> String

@external(erlang, "binary", "at")
fn byte_at(text: String, position: Int) -> Int

pub fn accepts_json(req: request.Request(a)) -> Result(Nil, Failure) {
  accepts_media(req, "application/json")
}

pub fn accepts_events(req: request.Request(a)) -> Result(Nil, Failure) {
  accepts_media(req, "text/event-stream")
}

fn accepts_media(
  req: request.Request(a),
  media: String,
) -> Result(Nil, Failure) {
  case request.get_header(req, "accept") {
    Error(_) -> Ok(Nil)
    Ok(header) -> {
      let ranges = case string.code_unit_size(header) <= 8192 {
        True -> accept.parse(header)
        False -> Error(Nil)
      }
      case ranges {
        Ok(ranges) ->
          case accept.media_quality(ranges, media) > 0 {
            True -> Ok(Nil)
            False ->
              Error(Failure(
                406,
                "not_acceptable",
                "Unsupported response media type",
              ))
          }
        Error(_) ->
          Error(Failure(406, "not_acceptable", "Invalid Accept header"))
      }
    }
  }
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
  scalars.take(text, limit)
}

/// One segment in a declarative route pattern.
pub type Segment {
  /// Matches an exact literal path segment.
  Lit(String)
  /// Captures a single path segment.
  Param
  /// Matches zero or more trailing segments in tail position, capturing
  /// them joined with `"/"` (or `""` when empty). Non-tail `Rest` fails closed.
  Rest
}

/// Which response media types a declarative route serves.
pub type Representation {
  JsonRepresentation
  EventRepresentation
  JsonOrEvents
  AnyRepresentation
}

/// What request body validation `dispatch` runs before calling a route handler.
pub type BodyKind {
  JsonBody
  EmptyBody
  RawBody
}

/// Which query parameters a declarative route accepts.
pub type Query {
  /// Only these names, each at most once. Anything else is a `400`.
  Query(List(String))
  /// Any query, unread, as a static file server ignores a cache-busting
  /// `?v=2`. `Matched.query` is empty.
  IgnoredQuery
}

/// Request parts extracted and validated by `dispatch`.
pub type Matched {
  Matched(
    params: List(String),
    query: List(#(String, String)),
    body: Option(Dynamic),
    wants_events: Bool,
  )
}

/// A declarative HTTP route handled by `dispatch`.
pub type Route(ctx) {
  Route(
    method: http.Method,
    path: List(Segment),
    representation: Representation,
    query: Query,
    body: BodyKind,
    handle: fn(ctx, request.Request(BitArray), Matched) ->
      Result(response.Response(mist.ResponseData), Failure),
  )
}

/// Match `path` against `pattern`, returning captured `Param` and trailing
/// `Rest` strings in pattern order. `Rest` matches only in tail position and
/// appends the remaining segments joined with `"/"` (or `""` when empty);
/// non-tail `Rest` fails closed.
pub fn match_segments(
  pattern: List(Segment),
  path: List(String),
) -> Option(List(String)) {
  match_segments_acc(pattern, path, [])
}

fn match_segments_acc(
  pattern: List(Segment),
  path: List(String),
  acc: List(String),
) -> Option(List(String)) {
  case pattern, path {
    [], [] -> Some(list.reverse(acc))
    [Rest], rest -> Some(list.reverse([string.join(rest, "/"), ..acc]))
    [Rest, ..], _ -> None
    [Lit(expected), ..pat_rest], [actual, ..path_rest] if expected == actual ->
      match_segments_acc(pat_rest, path_rest, acc)
    [Param, ..pat_rest], [actual, ..path_rest] ->
      match_segments_acc(pat_rest, path_rest, [actual, ..acc])
    _, _ -> None
  }
}

/// Return a `405 Method Not Allowed` problem response with an `Allow` header
/// listing the distinct uppercase `allowed` methods in order.
pub fn method_not_allowed(
  allowed: List(http.Method),
  detail: String,
) -> response.Response(mist.ResponseData) {
  let allow =
    allowed
    |> list.unique
    |> list.map(fn(method) { string.uppercase(http.method_to_string(method)) })
    |> string.join(", ")
  fail(Failure(405, "method_not_allowed", detail))
  |> response.set_header("allow", allow)
}

/// Match `req` against `routes` for `path`, validating method, `Accept`,
/// query parameters, and request body before invoking the matching handler.
/// When patterns of different shapes match one path, only the most specific
/// ones name the resource: a literal segment outranks a `Param`, which
/// outranks `Rest`, and a pattern that ends outranks a `Rest` that matched
/// nothing. So a literal route's methods alone decide `405` and
/// `Allow`, even where a wildcard would also match.
pub fn dispatch(
  routes: List(Route(ctx)),
  ctx: ctx,
  path: List(String),
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let path_matches =
    list.filter_map(routes, fn(route) {
      match_segments(route.path, path)
      |> option.map(fn(params) { #(route, params) })
      |> option.to_result(Nil)
    })
    |> most_specific
  case path_matches {
    [] -> fail(Failure(404, "not_found", "resource not found"))
    _ -> dispatch_matched(path_matches, ctx, req)
  }
}

fn dispatch_matched(
  path_matches: List(#(Route(ctx), List(String))),
  ctx: ctx,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  case list.find(path_matches, fn(entry) { { entry.0 }.method == req.method }) {
    Error(Nil) -> {
      let allowed =
        list.map(path_matches, fn(entry) { { entry.0 }.method })
        |> list.unique
      method_not_allowed(allowed, "method is not allowed for this resource")
    }
    Ok(#(route, params)) ->
      case run_route(route, ctx, req, params) {
        Ok(reply) -> reply
        Error(failure) -> fail(failure)
      }
  }
}

fn run_route(
  route: Route(ctx),
  ctx: ctx,
  req: request.Request(BitArray),
  params: List(String),
) -> Result(response.Response(mist.ResponseData), Failure) {
  use events <- result.try(case route.representation {
    JsonRepresentation -> accepts_json(req) |> result.replace(False)
    EventRepresentation -> accepts_events(req) |> result.replace(True)
    JsonOrEvents -> wants_events(req)
    AnyRepresentation -> Ok(False)
  })
  use query <- result.try(case route.query {
    Query(allowed) -> parameters(req, allowed)
    IgnoredQuery -> Ok([])
  })
  use body <- result.try(case route.body {
    JsonBody -> json_body(req) |> result.map(Some)
    EmptyBody -> empty_body(req) |> result.replace(None)
    RawBody -> Ok(None)
  })
  route.handle(ctx, req, Matched(params, query, body, events))
}

/// The matches whose patterns rank highest, in their declared order.
fn most_specific(
  matches: List(#(Route(ctx), List(String))),
) -> List(#(Route(ctx), List(String))) {
  let ranked =
    list.map(matches, fn(entry) { #(specificity({ entry.0 }.path), entry) })
  let best =
    list.fold(ranked, [], fn(best, item) {
      case compare_ranks(item.0, best) {
        order.Gt -> item.0
        _ -> best
      }
    })
  list.filter_map(ranked, fn(item) {
    case item.0 == best {
      True -> Ok(item.1)
      False -> Error(Nil)
    }
  })
}

/// Each segment's rank, then the pattern's end, which ranks above `Rest`: a
/// trailing `Rest` also matches the path that stops before it, and there the
/// pattern that ends names the resource, so `/x` outranks `/x/*` for `/x`.
fn specificity(pattern: List(Segment)) -> List(Int) {
  list.map(pattern, fn(segment) {
    case segment {
      Lit(_) -> 3
      Param -> 2
      Rest -> 0
    }
  })
  |> list.append([1])
}

/// Segment by segment. Two patterns that match one path differ in length only
/// by a `Rest` that matched nothing, which the end marker outranks.
fn compare_ranks(left: List(Int), right: List(Int)) -> order.Order {
  case left, right {
    [], [] -> order.Eq
    [], _ -> order.Lt
    _, [] -> order.Gt
    [l, ..left], [r, ..right] ->
      case int.compare(l, r) {
        order.Eq -> compare_ranks(left, right)
        other -> other
      }
  }
}
