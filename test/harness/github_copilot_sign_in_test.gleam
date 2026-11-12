//// Pins credential bytes through the public device-flow callback. The fixture
//// supplies malformed entitlement fields and lookup failure, not private builders.

import albedo/harness/extensions/github_copilot/accounts
import gleam/dict
import gleam/dynamic
import gleam/list
import gleam/string

@external(erlang, "albedo_sdk_io_test_support", "with_responses")
fn with_responses(
  environment: String,
  replies: List(#(String, Int, String)),
  body: fn(String) -> Nil,
) -> Nil

fn credential() -> Result(dict.Dict(String, dynamic.Dynamic), String) {
  accounts.device_flow().credential(
    dict.from_list([#("access_token", dynamic.string("gho_secret"))]),
  )
}

pub fn entitlement_lookup_preserves_credential_bytes_test() -> Nil {
  list.each(
    [
      #(500, "{}", "f49a3f81", "", "GitHub Copilot", ""),
      #(
        200,
        "{\"login\":7,\"endpoints\":{\"api\":\"\"}}",
        "f49a3f81",
        "",
        "GitHub Copilot",
        "",
      ),
      #(
        200,
        "{\"login\":\"octo\",\"endpoints\":{\"api\":\"https://api.example.test//\"}}",
        "octo",
        "octo",
        "octo",
        "https://api.example.test",
      ),
    ],
    fn(case_) {
      use _ <- with_responses("COPILOT_GITHUB_API", [
        #("/copilot_internal/user", case_.0, case_.1),
      ])
      let assert Ok(saved) = credential()
      let expected = [
        #("type", "oauth"),
        #("access", "gho_secret"),
        #("accountId", case_.2),
        #("login", case_.3),
        #("label", case_.4),
      ]
      let expected = case case_.5 {
        "" -> expected
        endpoint -> [#("endpointsApi", endpoint), ..expected]
      }
      assert saved
        == expected
        |> list.map(fn(pair) { #(pair.0, dynamic.string(pair.1)) })
        |> dict.from_list
    },
  )
}

pub fn explicit_denial_rejects_the_token_test() -> Nil {
  list.each([#("true", "Copilot Free"), #("false", "subscription")], fn(case_) {
    use _ <- with_responses("COPILOT_GITHUB_API", [
      #(
        "/copilot_internal/user",
        200,
        "{\"chat_enabled\":false,\"can_signup_for_limited\":" <> case_.0 <> "}",
      ),
    ])
    let assert Error(reason) = credential()
    assert string.contains(reason, case_.1)
  })
}
