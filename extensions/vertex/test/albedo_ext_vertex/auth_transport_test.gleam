//// Vertex's token request keeps the usage driver's exact transport failure
//// detail in its error, with status 0 for a request that got no response.

import albedo_ext_vertex/auth
import albedo_sdk/usage_feed
import gleam/option.{Some}

/// Nothing listens on port 1 of the loopback address.
const unreachable = "http://127.0.0.1:1/token"

pub fn a_transport_failure_keeps_status_zero_and_native_detail_test() -> Nil {
  let #(status, detail) =
    usage_feed.http_request(
      "POST",
      unreachable,
      [#("content-type", "application/x-www-form-urlencoded")],
      Some(
        "grant_type=refresh_token&client_id=id&client_secret=secret&refresh_token=refresh",
      ),
    )
  assert status == 0
  assert detail != ""
  assert auth.access_token(auth.RefreshToken(
      "id",
      "secret",
      "refresh",
      unreachable,
      False,
    ))
    == Error("Vertex token request failed (0): " <> detail)
}
