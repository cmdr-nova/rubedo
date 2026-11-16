//// The extension-facing HTTP API contract: problem failures, bounded JSON
//// replies, strict request decoding, content negotiation, validators, and
//// paging tokens. The daemon's HTTP adapter and extension services share
//// these definitions so both follow the same wire conventions.

import albedo/harness/ssh
import albedo/text_scalars
import albedo_clock
import albedo_protect
import gleam/bit_array
import gleam/bool
import gleam/bytes_tree
import gleam/crypto
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/charlist.{type Charlist}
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

/// A native term as JSON text, encoded by OTP's `json` module.
pub fn encode_dynamic(value: Dynamic) -> String {
  iolist_to_binary(otp_json_encode(value))
}

/// A native term as JSON, encoded by OTP's `json` module.
pub fn dynamic_json(value: Dynamic) -> json.Json {
  binary_json(iolist_to_binary(otp_json_encode(value)))
}

/// RFC 3339 UTC text with millisecond precision. Negative times clamp to the
/// epoch.
pub fn timestamp(milliseconds: Int) -> String {
  system_time_to_rfc3339(int.max(0, milliseconds), [
    Unit(Millisecond),
    Offset(charlist.from_string("Z")),
  ])
  |> charlist.to_string
}

/// The strong validator for an encoded representation: its quoted SHA-256.
pub fn etag(encoded: String) -> String {
  let hash =
    crypto.hash(crypto.Sha256, bit_array.from_string(encoded))
    |> bit_array.base16_encode
    |> string.lowercase
  "\"" <> hash <> "\""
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

/// The state a `page_token` for `binding` carries.
pub fn page_state(
  secret: String,
  binding: String,
  token: String,
) -> Result(String, PageStateError) {
  use #(encoded, signature) <- result.try(
    case string.byte_size(token) <= 16_384 {
      True ->
        case split_global(token, ".") {
          [encoded, signature] -> Ok(#(encoded, signature))
          _ -> Error(ContinuationInvalid)
        }
      False -> Error(ContinuationInvalid)
    },
  )
  use mac <- result.try(
    base64_url_decode(signature) |> result.replace_error(ContinuationInvalid),
  )
  use <- bool.guard(
    !crypto.secure_compare(token_mac(secret, encoded), mac),
    Error(ContinuationInvalid),
  )
  use payload <- result.try(
    base64_url_decode(encoded)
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

/// Unpadded URL-safe base64, decoded as strictly as OTP's `base64` module
/// does. That module raises on invalid input.
fn base64_url_decode(text: String) -> Result(BitArray, Nil) {
  let options =
    dict.from_list([
      #(atom.create("mode"), atom.to_dynamic(atom.create("urlsafe"))),
      #(atom.create("padding"), dynamic.bool(False)),
    ])
  albedo_protect.attempt(fn() { otp_base64_decode(text, options) })
  |> result.replace_error(Nil)
}

/// At most `limit` bytes of `text` from byte `offset`, ending on a UTF-8
/// boundary: the slice, where it ends, and whether that is the end of
/// `text`. Only bytes are inspected, so `text` may be any binary.
pub fn content_slice(
  text: String,
  offset: Int,
  limit: Int,
) -> Result(#(String, Int, Bool), String) {
  let size = string.byte_size(text)
  case offset >= 0 && offset <= size {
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
      case int.bitwise_and(byte_at(text, end), 0xC0) == 0x80 {
        True -> utf8_end(text, end - 1, size)
        False -> end
      }
  }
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

/// Rank supported representations while respecting a specific q=0
/// exclusion over a less specific wildcard. JSON wins a tie so `*/*` never
/// starts a stream.
fn negotiate_accept(header: String, live: Bool) -> Result(Bool, String) {
  let ranges = case string.byte_size(header) <= 8192 {
    True ->
      split_global(header, ",")
      |> list.try_map(fn(part) { media_range(string.trim(part)) })
    False -> Error(Nil)
  }
  case ranges {
    Error(Nil) -> Error("Invalid Accept header")
    Ok(ranges) -> {
      let json_quality =
        media_quality("application", "application/json", ranges)
      let events_quality = case live {
        True -> media_quality("text", "text/event-stream", ranges)
        False -> 0
      }
      case json_quality, events_quality {
        0, 0 -> Error("Unsupported response media type")
        _, _ -> Ok(events_quality > json_quality)
      }
    }
  }
}

/// One element of an Accept-style header: its lowercase media type or
/// coding and its quality in thousandths. The daemon reads Accept-Encoding
/// with it too.
pub fn media_range(range: String) -> Result(#(String, Int), Nil) {
  let #(kind, parameters) = case split_global(string.lowercase(range), ";") {
    [kind, ..parameters] -> #(kind, parameters)
    [] -> #("", [])
  }
  let media = string.trim(kind)
  let qualities =
    list.filter_map(parameters, fn(parameter) {
      case split_once(string.trim(parameter), "=") {
        ["q", value] -> Ok(string.trim(value))
        _ -> Error(Nil)
      }
    })
  case string.byte_size(media) > 0, qualities {
    False, _ -> Error(Nil)
    True, [] -> Ok(#(media, 1000))
    True, [value] -> quality(value) |> result.map(fn(q) { #(media, q) })
    True, _ -> Error(Nil)
  }
}

fn quality(value: String) -> Result(Int, Nil) {
  case value {
    "1" -> Ok(1000)
    "0" -> Ok(0)
    "1." <> rest ->
      case string.byte_size(rest) <= 3 && all_bytes(rest, fn(c) { c == 0x30 }) {
        True -> Ok(1000)
        False -> Error(Nil)
      }
    "0." <> rest -> {
      let size = string.byte_size(rest)
      case
        size > 0
        && size <= 3
        && all_bytes(rest, fn(c) { c >= 0x30 && c <= 0x39 })
      {
        True -> int.parse(rest <> string.repeat("0", 3 - size))
        False -> Error(Nil)
      }
    }
    _ -> Error(Nil)
  }
}

fn all_bytes(text: String, accept: fn(Int) -> Bool) -> Bool {
  all_bytes_loop(bit_array.from_string(text), accept)
}

fn all_bytes_loop(bytes: BitArray, accept: fn(Int) -> Bool) -> Bool {
  case bytes {
    <<byte, rest:bytes>> -> accept(byte) && all_bytes_loop(rest, accept)
    _ -> True
  }
}

/// The quality of the most specific range matching `media`: the exact type,
/// then `kind/*`, then `*/*`. Zero when none matches.
fn media_quality(
  kind: String,
  media: String,
  ranges: List(#(String, Int)),
) -> Int {
  let wildcard = kind <> "/*"
  let matches =
    list.filter_map(ranges, fn(range) {
      let #(name, quality) = range
      case name == media, name == wildcard, name == "*/*" {
        True, _, _ -> Ok(#(2, quality))
        _, True, _ -> Ok(#(1, quality))
        _, _, True -> Ok(#(0, quality))
        _, _, _ -> Error(Nil)
      }
    })
  let specificity =
    list.fold(matches, -1, fn(best, found) { int.max(best, found.0) })
  list.fold(matches, 0, fn(best, found) {
    case found.0 == specificity {
      True -> int.max(best, found.1)
      False -> best
    }
  })
}

type Rfc3339Option {
  Unit(TimeUnit)
  Offset(Charlist)
}

type TimeUnit {
  Millisecond
}

type SplitOption {
  Global
}

fn split_global(text: String, separator: String) -> List(String) {
  binary_split(text, separator, [Global])
}

@external(erlang, "json", "encode")
fn otp_json_encode(value: Dynamic) -> Dynamic

@external(erlang, "erlang", "iolist_to_binary")
fn iolist_to_binary(data: Dynamic) -> String

@external(erlang, "gleam_stdlib", "identity")
fn binary_json(encoded: String) -> json.Json

@external(erlang, "calendar", "system_time_to_rfc3339")
fn system_time_to_rfc3339(time: Int, options: List(Rfc3339Option)) -> Charlist

@external(erlang, "base64", "decode")
fn otp_base64_decode(
  text: String,
  options: dict.Dict(atom.Atom, Dynamic),
) -> BitArray

@external(erlang, "binary", "split")
fn binary_split(
  text: String,
  separator: String,
  options: List(SplitOption),
) -> List(String)

@external(erlang, "binary", "split")
fn split_once(text: String, separator: String) -> List(String)

@external(erlang, "binary", "part")
fn binary_part(text: String, start: Int, length: Int) -> String

@external(erlang, "binary", "at")
fn byte_at(text: String, position: Int) -> Int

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
