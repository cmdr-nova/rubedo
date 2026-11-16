//// RFC 8628 device authorization, as every client of it runs it: ask for a
//// code, show it, poll the token endpoint until the person approves, and hand
//// the token response to the provider's own credential builder.
////
//// A provider describes its flow with `oauth.DeviceFlow`. `oauth.device_start`
//// encodes the request bodies and calls `start` here. GitHub Copilot and
//// OpenCode Go both use it.
////
//// The token response is passed on whole, because providers disagree about
//// what matters in it. GitHub's account needs the access token. OpenCode Go's
//// needs its rotating refresh token and the organization it was granted.

import albedo/harness/sdk/http
import albedo_clock
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/float
import gleam/int
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const default_expires_s = 900

const default_interval_s = 5

const slow_down_ms = 5000

const expired = "The device code expired; start the sign-in again."

/// One device flow with its request bodies already encoded.
pub type Flow {
  Flow(
    /// Base URL of the authorization server.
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
    /// The text a waiting sign-in reports.
    progress: String,
    /// The text shown with the code, given the user code and the
    /// verification URL.
    instructions: fn(String, String) -> String,
    /// Builds the credential from the decoded token response.
    credential: fn(Dict(String, Dynamic)) ->
      Result(Dict(String, Dynamic), String),
  )
}

/// Ask for a device code. On success return the verification URL, the
/// instructions, and the function that polls until approval, reporting
/// progress through its argument. A poll waits for the interval or until the
/// polling process receives an `{input, _}` message.
pub fn start(
  flow: Flow,
) -> Result(
  #(
    String,
    String,
    fn(fn(String) -> Nil) -> Result(Dict(String, Dynamic), String),
  ),
  String,
) {
  let server = trim(flow.server)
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
                * 1000
              let deadline = albedo_clock.system_ms() + expires_in * 1000
              let url = verification_url(started, server)
              let instructions = flow.instructions(user_code, url)
              let complete = fn(progress) {
                poll(flow, device_code, interval, deadline, progress)
              }
              Ok(#(url, instructions, complete))
            }
            _, _ -> Error(incomplete_authorization)
          }
        None -> Error(incomplete_authorization)
      }
    Ok(#(status, response)) ->
      Error(http.failure("Device authorization", status, response))
    Error(reason) -> Error(reason)
  }
}

const incomplete_authorization =
  "The device authorization response was incomplete."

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

/// Poll until the person approves. GitHub answers 200 with an error code.
/// RFC 8628 servers answer 400 or 428 with one. Both are readable here.
fn poll(
  flow: Flow,
  device_code: String,
  interval: Int,
  deadline: Int,
  progress: fn(String) -> Nil,
) -> Result(Dict(String, Dynamic), String) {
  case albedo_clock.system_ms() >= deadline {
    True -> Error(expired)
    False -> {
      progress(flow.progress)
      let _ =
        process.new_selector()
        |> process.select_record(atom.create("input"), 1, fn(_) { Nil })
        |> process.selector_receive(interval)
      case request(flow, flow.token_path, flow.token_body(device_code)) {
        Ok(#(status, response))
          if status == 200 || status == 400 || status == 428
        ->
          answered(
            flow,
            response,
            device_code,
            interval,
            deadline,
            progress,
            status,
          )
        Ok(#(status, response)) ->
          Error(http.failure("Device token exchange", status, response))
        Error(reason) -> Error(reason)
      }
    }
  }
}

/// `status` is what the poll answered with. An RFC 8628 server reports its
/// pending and refused states in this body while answering 400 or 428, so an
/// error the body does not name is the exchange's failure at that status.
fn answered(
  flow: Flow,
  response: BitArray,
  device_code: String,
  interval: Int,
  deadline: Int,
  progress: fn(String) -> Nil,
  status: Int,
) -> Result(Dict(String, Dynamic), String) {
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
    Some(object), Some(_), _ -> flow.credential(object)
    _, _, Some("authorization_pending") ->
      poll(flow, device_code, interval, deadline, progress)
    Some(object), _, Some("slow_down") -> {
      let wait = case positive_int(dict.get(object, "interval"), 0) {
        0 -> interval + slow_down_ms
        seconds -> int.max(seconds * 1000, interval + slow_down_ms)
      }
      poll(flow, device_code, wait, deadline, progress)
    }
    _, _, Some("expired_token") -> Error(expired)
    _, _, Some("access_denied") -> Error("The authorization was denied.")
    _, _, Some(error) -> Error("The authorization failed: " <> error)
    _, _, None if status == 400 || status == 428 ->
      Error(http.failure("Device token exchange", status, response))
    _, _, None -> Error("The device token response was incomplete.")
  }
}

fn request(
  flow: Flow,
  path: String,
  body: #(String, String),
) -> Result(#(Int, BitArray), String) {
  let url = trim(flow.server) <> path
  case
    http.request(
      "post",
      url,
      flow.headers,
      Some(http.Body(body.0, <<body.1:utf8>>)),
      http.Timeouts(30_000, 10_000),
    )
  {
    Ok(response) -> Ok(#(response.status, response.body))
    Error(_) -> {
      let host = case parse(url) {
        Ok(Parts(host: Some(host), ..)) -> host
        _ -> ""
      }
      Error("could not reach " <> host)
    }
  }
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
