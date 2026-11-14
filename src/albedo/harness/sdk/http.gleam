//// Ordinary credential/service HTTP calls. Streaming stays with its protocol owner.

import gleam/json
import gleam/option.{type Option}
import gleam/uri

pub type Timeouts {
  Timeouts(request_ms: Int, connect_ms: Int)
}

/// GET a buffered response as `#(status, body)`, including non-2xx statuses.
/// Timeouts are milliseconds. Transport failures return an error string.
pub fn get(
  url: String,
  headers: List(#(String, String)),
  timeouts: Timeouts,
) -> Result(#(Int, BitArray), String) {
  get_body(url, headers, timeouts.request_ms, timeouts.connect_ms)
}

/// GET a buffered response without following redirects. Non-2xx statuses remain
/// responses. Timeouts are milliseconds; transport failures return error strings.
pub fn get_no_redirect(
  url: String,
  headers: List(#(String, String)),
  timeouts: Timeouts,
) -> Result(#(Int, BitArray), String) {
  get_body_no_redirect(url, headers, timeouts.request_ms, timeouts.connect_ms)
}

@external(erlang, "albedo_http", "get_body_no_redirect")
fn get_body_no_redirect(
  url: String,
  headers: List(#(String, String)),
  timeout: Int,
  connect: Int,
) -> Result(#(Int, BitArray), String)

/// Serialize and POST JSON with application/json content type.
/// Return status and buffered bytes even on non-2xx responses. Transport and
/// timeout failures return errors; callers validate status and decode the body.
pub fn post_json(
  url: String,
  headers: List(#(String, String)),
  body: json.Json,
  timeouts: Timeouts,
) -> Result(#(Int, BitArray), String) {
  post_body(
    url,
    headers,
    "application/json",
    json.to_string(body),
    timeouts.request_ms,
    timeouts.connect_ms,
  )
}

/// POST URL-encoded fields with application/x-www-form-urlencoded content
/// type. Return status and buffered bytes, including non-2xx responses.
/// Timeouts are milliseconds; transport failures return errors.
pub fn post_form(
  url: String,
  headers: List(#(String, String)),
  fields: List(#(String, String)),
  timeouts: Timeouts,
) -> Result(#(Int, BitArray), String) {
  post_body(
    url,
    headers,
    "application/x-www-form-urlencoded",
    uri.query_to_string(fields),
    timeouts.request_ms,
    timeouts.connect_ms,
  )
}

/// GET a buffered response as `#(status, headers, body)`, including non-2xx
/// statuses. Timeout and transport failures return errors.
pub fn get_with_headers(
  url: String,
  headers: List(#(String, String)),
  timeouts: Timeouts,
) -> Result(#(Int, List(#(String, String)), BitArray), String) {
  get_response(url, headers, timeouts.request_ms, timeouts.connect_ms)
}

@external(erlang, "albedo_http", "get_response")
fn get_response(
  url: String,
  headers: List(#(String, String)),
  timeout: Int,
  connect: Int,
) -> Result(#(Int, List(#(String, String)), BitArray), String)

@external(erlang, "albedo_http", "get_body")
fn get_body(
  url: String,
  headers: List(#(String, String)),
  timeout: Int,
  connect: Int,
) -> Result(#(Int, BitArray), String)

@external(erlang, "albedo_http", "post_body")
fn post_body(
  url: String,
  headers: List(#(String, String)),
  content_type: String,
  body: String,
  timeout: Int,
  connect: Int,
) -> Result(#(Int, BitArray), String)

/// A payload carries its content type separately from the request headers.
pub type Body {
  Body(content_type: String, bytes: BitArray)
}

pub type Response {
  Response(status: Int, headers: List(#(String, String)), body: BitArray)
}

/// Make an ordinary HTTP request. Non-success statuses remain responses.
/// Transport errors contain the native detail, formatted without line wrapping.
pub fn request(
  method: String,
  url: String,
  headers: List(#(String, String)),
  body: Option(Body),
  timeouts: Timeouts,
) -> Result(Response, String) {
  request_native(
    method,
    url,
    headers,
    body,
    timeouts.request_ms,
    timeouts.connect_ms,
  )
}

@external(erlang, "albedo_http", "request_sdk")
fn request_native(
  method: String,
  url: String,
  headers: List(#(String, String)),
  body: Option(Body),
  timeout: Int,
  connect: Int,
) -> Result(Response, String)

/// Format a failed status with at most the first 2 KiB of response bytes.
@external(erlang, "albedo_http", "failure")
pub fn failure(what: String, status: Int, body: BitArray) -> String

/// Resolve redirect locations concurrently, retaining URLs that fail or time out.
@external(erlang, "albedo_http", "locations")
pub fn locations(urls: List(String), timeout_ms: Int) -> List(String)
