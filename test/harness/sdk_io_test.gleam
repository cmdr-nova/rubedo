//// The SDK's raw response bytes, response headers and command exit/timeout
//// contract are not exposed by provider E2E scenarios. Exercise the public
//// boundary against a loopback socket and real operating-system commands.

import albedo/harness/extensions/vertex/auth
import albedo/harness/sdk/http
import albedo/harness/sdk/subprocess
import gleam/option.{type Option, None, Some}
import gleam/string

pub fn request_without_body_preserves_headers_status_and_bytes_test() -> Nil {
  with_endpoint(fn(url) {
    let assert Ok(response) =
      http.request("gEt", url, [], None, http.Timeouts(1000, 1000))
    assert response.status == 418
    assert response.body == <<0, 255, 42>>
    assert response.headers |> has_header("x-sdk-fixture", "present")
  })
}

pub fn request_with_body_sends_content_type_and_bytes_test() -> Nil {
  with_endpoint(fn(url) {
    let assert Ok(response) =
      http.request(
        "POST",
        url,
        [],
        Some(http.Body("application/octet-stream", <<0, 255, 42>>)),
        http.Timeouts(1000, 1000),
      )
    assert response.status == 418
    assert response.body == <<0, 255, 42>>
  })
}

fn has_header(
  headers: List(#(String, String)),
  name: String,
  value: String,
) -> Bool {
  case headers {
    [] -> False
    [#(key, found), ..rest] ->
      case string.lowercase(key) == name && found == value {
        True -> True
        False -> has_header(rest, name, value)
      }
  }
}

pub fn connection_failure_retains_native_detail_test() -> Nil {
  with_unreachable(fn(url) {
    let assert Error(detail) =
      http.request("gEt", url, [], None, http.Timeouts(1000, 1000))
    assert string.contains(detail, "socket_closed_remotely")
      || string.contains(detail, "econnreset")
  })
}

pub fn command_retains_success_and_failed_stdout_test() -> Nil {
  assert subprocess.execute("sh", ["-c", "printf success"], None, Some(1000))
    == #(0, "success")
  assert subprocess.execute(
      "sh",
      ["-c", "printf failure; exit 7"],
      None,
      Some(1000),
    )
    == #(7, "failure")
}

pub fn command_timeout_returns_status_126_test() -> Nil {
  assert subprocess.execute("sleep", ["10"], None, Some(20))
    == #(126, "the command timed out")
}

@external(erlang, "albedo_sdk_io_test_support", "with_endpoint")
fn with_endpoint(run: fn(String) -> Nil) -> Nil

@external(erlang, "albedo_sdk_io_test_support", "with_unreachable")
fn with_unreachable(run: fn(String) -> Nil) -> Nil

/// The token adapter retains the usage driver's exact transport failure detail.
pub fn vertex_transport_failure_keeps_status_zero_and_native_detail_test() -> Nil {
  with_unreachable(fn(url) {
    let #(status, detail) =
      legacy_request(
        "POST",
        url,
        [#("content-type", "application/x-www-form-urlencoded")],
        Some(
          "grant_type=refresh_token&client_id=id&client_secret=secret&refresh_token=refresh",
        ),
      )
    assert status == 0
    assert auth.access_token(auth.RefreshToken(
        "id",
        "secret",
        "refresh",
        url,
        False,
      ))
      == Error("Vertex token request failed (0): " <> detail)
  })
}

@external(erlang, "albedo_usage_core", "http_request")
fn legacy_request(
  method: String,
  url: String,
  headers: List(#(String, String)),
  body: Option(String),
) -> #(Int, String)

pub fn unsupported_methods_fail_before_transport_test() -> Nil {
  assert http.request(
      "unrecognized-method",
      "http://invalid",
      [],
      None,
      http.Timeouts(1000, 1000),
    )
    == Error("unsupported HTTP method")
}
