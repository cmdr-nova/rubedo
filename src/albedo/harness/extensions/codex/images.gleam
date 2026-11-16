//// Codex image generation wire transport. Shared imagegen admission owns
//// the worker that calls it.

import albedo/harness/sdk/env
import albedo/harness/sdk/network_context
import albedo/openai_api/transport
import albedo_clock
import gleam/bit_array
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/string_tree
import gleam/uri

const max_body = 8_388_608

const max_request = 35_651_584

const timeout_ms = 600_000

const codex_base = "https://chatgpt.com/backend-api/codex"

/// Posts an image request and answers `#(status, request_id, body)`. A
/// failure after the request may have been sent says its outcome is unknown.
pub fn post(
  url: String,
  token: String,
  account: String,
  session: String,
  call_id: String,
  body: String,
) -> Result(#(Int, String, String), String) {
  case string.byte_size(body) <= max_request {
    False -> Error("image generation request exceeds body limit")
    True ->
      case destination(url, token, account) {
        Ok(destination) ->
          request(destination, token, account, session, call_id, body)
        Error(reason) -> Error(reason)
      }
  }
}

/// Validates again at the credential-bearing boundary, independently of
/// settings. Offline fixtures must opt in and use these non-secret synthetic
/// credentials.
fn destination(
  url: String,
  token: String,
  account: String,
) -> Result(String, String) {
  case url {
    "https://chatgpt.com/backend-api/codex" <> path
      if path == "/images/generations" || path == "/images/edits"
    ->
      case env.get("ALBEDO_TEST_CODEX_IMAGE_ENDPOINT") {
        "" -> Ok(codex_base <> path)
        endpoint
          if token == "image-fixture-access"
          && account == "image-fixture-account"
        -> fixture_destination(endpoint, path)
        _ -> Error("image fixture endpoint requires synthetic credentials")
      }
    _ -> Error("unsupported Codex image destination")
  }
}

fn fixture_destination(
  endpoint: String,
  path: String,
) -> Result(String, String) {
  // `uri.parse` lowercases the scheme, so the raw text must name it too.
  case uri.parse(endpoint), string.starts_with(endpoint, "http:") {
    Ok(uri.Uri(scheme: Some("http"), host: Some(host), ..) as parsed), True
      if host == "127.0.0.1" || host == "::1"
    ->
      case parsed.userinfo, parsed.query, parsed.fragment {
        None, None, None -> Ok(trim_slashes(endpoint) <> path)
        _, _, _ -> Error("invalid image fixture endpoint")
      }
    _, _ -> Error("image fixture endpoint must use HTTP numeric loopback")
  }
}

fn trim_slashes(text: String) -> String {
  case string.ends_with(text, "/") {
    True -> trim_slashes(string.remove_suffix(text, "/"))
    False -> text
  }
}

fn request(
  url: String,
  token: String,
  account: String,
  session: String,
  call_id: String,
  body: String,
) -> Result(#(Int, String, String), String) {
  let headers = [
    #("authorization", "Bearer " <> token),
    #("chatgpt-account-id", account),
    #("session_id", session),
    #("x-client-request-id", call_id),
    #("x-codex-image-turn-id", call_id),
    #("content-type", "application/json"),
    #("accept", "application/json"),
  ]
  let deadline = albedo_clock.monotonic_ms() + timeout_ms
  case
    transport.open_once(
      network_context.connection_options(),
      url,
      headers,
      string_tree.from_string(body),
      10_000,
    )
  {
    Ok(connection) -> {
      let result = read(connection, deadline, 0, "", [], 0)
      transport.close(connection)
      result
    }
    Error(_) -> uncertain("", "connection failed")
  }
}

fn read(
  connection: transport.Connection,
  deadline: Int,
  status: Int,
  request_id: String,
  chunks: List(BitArray),
  size: Int,
) -> Result(#(Int, String, String), String) {
  let left = deadline - albedo_clock.monotonic_ms()
  case left > 0 {
    False -> uncertain(request_id, "deadline exceeded")
    True ->
      case transport.receive_within(connection, left) {
        Ok(transport.Headers(code, headers, final)) -> {
          let id =
            header(
              "x-codex-imagegen-request-id",
              headers,
              header("x-request-id", headers, ""),
            )
          case final {
            True -> Ok(#(code, id, ""))
            False -> read(connection, deadline, code, id, [], 0)
          }
        }
        Ok(transport.Data(data, final)) -> {
          let size = size + bit_array.byte_size(data)
          case size <= max_body, final {
            False, _ -> uncertain(request_id, "response body exceeds limit")
            True, True -> Ok(#(status, request_id, text([data, ..chunks])))
            True, False ->
              read(
                connection,
                deadline,
                status,
                request_id,
                [data, ..chunks],
                size,
              )
          }
        }
        Error(_) ->
          uncertain(request_id, "connection ended before complete response")
      }
  }
}

/// The received chunks, oldest first, as the body text. The caller decodes
/// it as JSON, which fails for bytes that are not UTF-8 just as it fails for
/// the empty text they become here.
fn text(chunks: List(BitArray)) -> String {
  chunks
  |> list.reverse
  |> bit_array.concat
  |> bit_array.to_string
  |> result.unwrap("")
}

fn header(
  name: String,
  headers: List(#(String, String)),
  default: String,
) -> String {
  case list.key_find(headers, name) {
    Ok(value) -> value
    Error(Nil) -> default
  }
}

fn uncertain(request_id: String, why: String) -> Result(a, String) {
  Error(
    "Codex image generation "
    <> why
    <> " (request_id="
    <> request_id
    <> "); outcome unknown; do not automatically retry",
  )
}
