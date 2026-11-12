//// Ordinary credential/service HTTP calls. Streaming stays with its protocol owner.

import gleam/json
import gleam/uri

pub type Timeouts {
  Timeouts(request_ms: Int, connect_ms: Int)
}

pub fn get(
  url: String,
  headers: List(#(String, String)),
  timeouts: Timeouts,
) -> Result(#(Int, BitArray), String) {
  get_body(url, headers, timeouts.request_ms, timeouts.connect_ms)
}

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
