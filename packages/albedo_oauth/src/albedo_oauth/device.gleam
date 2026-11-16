//// RFC 8628 device authorization, as every client of it runs it: ask for a
//// code, show it, and poll the token endpoint until the person approves.
////
//// The caller supplies the transport, as `send`, and the pause before each
//// poll, as `wait`, so its own network routes and its own way of waking a
//// waiting poll apply. The token response is returned whole, because
//// servers disagree about what matters in it: one client needs only the
//// access token, another a rotating refresh token and the organization it
//// was granted.

import albedo_clock
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/float
import gleam/http
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const default_expires_s = 900

const default_interval_s = 5

const slow_down_ms = 5000

/// One device flow, its request bodies already encoded.
pub type Flow {
  Flow(
    /// Base URL of the authorization server. Trailing slashes are dropped.
    server: String,
    /// Path answering the device-code request.
    code_path: String,
    /// Path answering each poll.
    token_path: String,
    /// Content type and body of the device-code request.
    code_body: #(String, String),
    /// Content type and body of each poll, given the device code.
    token_body: fn(String) -> #(String, String),
    /// Headers sent on every request.
    headers: List(#(String, String)),
    /// Sends one POST and answers its response, or `Error(Nil)` when the
    /// server could not be reached.
    send: fn(Request(BitArray)) -> Result(Response(BitArray), Nil),
  )
}

/// Which request a failure answered.
pub type Step {
  /// The device-code request.
  CodeRequest
  /// A poll of the token endpoint.
  TokenRequest
}

/// Why a device flow stopped.
pub type Error {
  /// `send` could not reach `host`.
  Unreachable(host: String)
  /// The server answered with a status the flow does not read.
  Refused(step: Step, status: Int, body: BitArray)
  /// A response lacked a field the flow needs.
  Incomplete(step: Step)
  /// The device code expired before the person approved it.
  Expired
  /// The person refused the authorization.
  Denied
  /// The server ended the authorization with this OAuth error code.
  Failed(code: String)
}

/// A device code the server issued.
pub type Authorization {
  Authorization(
    /// The code the person enters.
    user_code: String,
    /// Where the person enters it: the server's own complete URL when it
    /// sends one, else its verification URL, made absolute.
    verification_url: String,
    device_code: String,
    /// How long to wait between polls.
    interval_ms: Int,
    /// When the device code expires, in system milliseconds.
    expires_at_ms: Int,
  )
}

/// Ask the server for a device code.
pub fn authorize(flow: Flow) -> Result(Authorization, Error) {
  case request(flow, flow.code_path, flow.code_body) {
    Ok(#(200, response)) ->
      case decode_object(response) {
        Some(started) ->
          case
            nonempty(started, "device_code"),
            nonempty(started, "user_code")
          {
            Some(device_code), Some(user_code) -> {
              let expires_in =
                positive_int(dict.get(started, "expires_in"), default_expires_s)
              let interval =
                positive_int(dict.get(started, "interval"), default_interval_s)
              Ok(Authorization(
                user_code:,
                verification_url: verification_url(started, trim(flow.server)),
                device_code:,
                interval_ms: interval * 1000,
                expires_at_ms: albedo_clock.system_ms() + expires_in * 1000,
              ))
            }
            _, _ -> Error(Incomplete(CodeRequest))
          }
        None -> Error(Incomplete(CodeRequest))
      }
    Ok(#(status, response)) -> Error(Refused(CodeRequest, status, response))
    Error(error) -> Error(error)
  }
}

/// Poll until the person approves, and answer the decoded token response,
/// which holds a nonempty `access_token`. `wait` runs before each poll with
/// the interval to pause for. A `slow_down` answer lengthens the interval.
pub fn await_token(
  flow: Flow,
  authorization: Authorization,
  wait: fn(Int) -> Nil,
) -> Result(Dict(String, Dynamic), Error) {
  poll(flow, authorization, authorization.interval_ms, wait)
}

/// GitHub answers a pending poll 200 with an error code. RFC 8628 servers
/// answer 400 or 428 with one. Both are readable here.
fn poll(
  flow: Flow,
  authorization: Authorization,
  interval: Int,
  wait: fn(Int) -> Nil,
) -> Result(Dict(String, Dynamic), Error) {
  case albedo_clock.system_ms() >= authorization.expires_at_ms {
    True -> Error(Expired)
    False -> {
      wait(interval)
      let body = flow.token_body(authorization.device_code)
      case request(flow, flow.token_path, body) {
        Ok(#(status, response))
          if status == 200 || status == 400 || status == 428
        -> answered(flow, authorization, interval, wait, status, response)
        Ok(#(status, response)) ->
          Error(Refused(TokenRequest, status, response))
        Error(error) -> Error(error)
      }
    }
  }
}

/// `status` is what the poll answered with. An RFC 8628 server reports its
/// pending and refused states in this body while answering 400 or 428, so an
/// error the body does not name is the exchange's failure at that status.
fn answered(
  flow: Flow,
  authorization: Authorization,
  interval: Int,
  wait: fn(Int) -> Nil,
  status: Int,
  response: BitArray,
) -> Result(Dict(String, Dynamic), Error) {
  let decoded = decode_object(response)
  let token = option.then(decoded, nonempty(_, "access_token"))
  let error =
    option.then(decoded, fn(object) {
      dict.get(object, "error")
      |> result.try(fn(value) {
        decode.run(value, decode.string) |> result.replace_error(Nil)
      })
      |> option.from_result
    })
  case decoded, token, error {
    Some(object), Some(_), _ -> Ok(object)
    _, _, Some("authorization_pending") ->
      poll(flow, authorization, interval, wait)
    Some(object), _, Some("slow_down") -> {
      let slower = case positive_int(dict.get(object, "interval"), 0) {
        0 -> interval + slow_down_ms
        seconds -> int.max(seconds * 1000, interval + slow_down_ms)
      }
      poll(flow, authorization, slower, wait)
    }
    _, _, Some("expired_token") -> Error(Expired)
    _, _, Some("access_denied") -> Error(Denied)
    _, _, Some(code) -> Error(Failed(code))
    _, _, None if status == 400 || status == 428 ->
      Error(Refused(TokenRequest, status, response))
    _, _, None -> Error(Incomplete(TokenRequest))
  }
}

fn request(
  flow: Flow,
  path: String,
  body: #(String, String),
) -> Result(#(Int, BitArray), Error) {
  let url = trim(flow.server) <> path
  let unreachable =
    Unreachable(case parse(url) {
      Ok(Parts(host: Some(host), ..)) -> host
      _ -> ""
    })
  use built <- result.try(request.to(url) |> result.replace_error(unreachable))
  let built =
    list.fold(flow.headers, built, fn(built, header) {
      request.set_header(built, header.0, header.1)
    })
    |> request.set_method(http.Post)
    |> request.set_header("content-type", body.0)
    |> request.set_body(bit_array.from_string(body.1))
  case flow.send(built) {
    Ok(answer) -> Ok(#(answer.status, answer.body))
    Error(Nil) -> Error(unreachable)
  }
}

/// The server's own verification URL when it sends one, else its host with
/// the path it named.
fn verification_url(started: Dict(String, Dynamic), server: String) -> String {
  case text(started, "verification_uri_complete") {
    "" ->
      case text(started, "verification_uri") {
        "" -> server
        relative -> absolute(relative, server)
      }
    url -> absolute(url, server)
  }
}

/// The parts of a URL that `uri_string:parse` reports.
type Parts {
  Parts(
    scheme: Option(String),
    host: Option(String),
    port: Option(Int),
    path: String,
    query: String,
  )
}

fn absolute(url: String, server: String) -> String {
  case parse(url) {
    Ok(parts) if parts.host != None && parts.host != Some("") ->
      case web(parts) {
        True -> url
        False -> relative_to(url, server)
      }
    _ -> relative_to(url, server)
  }
}

fn relative_to(url: String, server: String) -> String {
  case parse(server), parse(url) {
    Ok(base), Ok(relative) ->
      case web(base) && base.host != Some("") && base.host != None {
        True -> join_base(base, relative)
        False -> server
      }
    _, _ -> server
  }
}

fn web(parts: Parts) -> Bool {
  parts.scheme == Some("http") || parts.scheme == Some("https")
}

fn join_base(base: Parts, relative: Parts) -> String {
  let port = case base.port {
    Some(number) -> ":" <> int.to_string(number)
    None -> ""
  }
  let path = case relative.path {
    "/" <> _ -> relative.path
    "" -> base.path
    _ -> base.path <> "/" <> relative.path
  }
  let query = case relative.query {
    "" -> ""
    value -> "?" <> value
  }
  option.unwrap(base.scheme, "")
  <> "://"
  <> option.unwrap(base.host, "")
  <> port
  <> path
  <> query
}

fn parse(url: String) -> Result(Parts, Nil) {
  let key = fn(name) { atom.create(name) }
  decode.run(uri_parse(url), {
    use scheme <- decode.optional_field(
      key("scheme"),
      None,
      decode.map(decode.string, Some),
    )
    use host <- decode.optional_field(
      key("host"),
      None,
      decode.map(decode.string, Some),
    )
    use port <- decode.optional_field(
      key("port"),
      None,
      decode.one_of(decode.map(decode.int, Some), [decode.success(None)]),
    )
    use path <- decode.optional_field(key("path"), "", decode.string)
    use query <- decode.optional_field(key("query"), "", decode.string)
    decode.success(Parts(scheme, host, port, path, query))
  })
  |> result.replace_error(Nil)
}

/// `url` without trailing slashes.
fn trim(url: String) -> String {
  case string.ends_with(url, "/") {
    True -> {
      let bytes = <<url:utf8>>
      let assert Ok(prefix) =
        bit_array.slice(bytes, 0, bit_array.byte_size(bytes) - 1)
      let assert Ok(prefix) = bit_array.to_string(prefix)
      trim(prefix)
    }
    False -> url
  }
}

fn decode_object(body: BitArray) -> Option(Dict(String, Dynamic)) {
  json.parse_bits(body, decode.dict(decode.string, decode.dynamic))
  |> option.from_result
}

/// The field when it is a nonempty string.
fn nonempty(object: Dict(String, Dynamic), field: String) -> Option(String) {
  case text(object, field) {
    "" -> None
    value -> Some(value)
  }
}

/// The field when it is a string, else `""`.
fn text(object: Dict(String, Dynamic), field: String) -> String {
  case dict.get(object, field) {
    Ok(value) -> decode.run(value, decode.string) |> result.unwrap("")
    Error(_) -> ""
  }
}

/// A positive integer, or a positive float rounded to one, else `default`.
fn positive_int(value: Result(Dynamic, Nil), default: Int) -> Int {
  let number =
    decode.one_of(decode.map(decode.int, Ok), [
      decode.map(decode.float, Error),
    ])
  case result.map(value, decode.run(_, number)) {
    Ok(Ok(Ok(whole))) if whole > 0 -> whole
    Ok(Ok(Error(fraction))) if fraction >. 0.0 -> float.round(fraction)
    _ -> default
  }
}

@external(erlang, "uri_string", "parse")
fn uri_parse(url: String) -> Dynamic
