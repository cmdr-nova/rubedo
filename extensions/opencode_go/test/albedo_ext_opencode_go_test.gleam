//// The sign-in and message-cache unit tests use albedo's shared test helpers or
//// another extension, so they stay in albedo's `test/harness/`. The OpenCode Go
//// end-to-end scenarios (`e2e/opencode_go_login_test.py`) cover the
//// extension through a daemon.

import albedo_ext_opencode_go/accounts
import albedo_file
import albedo_sdk/key_environment
import gleam/bit_array
import gleam/string
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn selection_preserves_an_oauth_refresh_transport_error_test() -> Nil {
  let home =
    "/tmp/albedo-opencode-refresh-" <> bit_array.base16_encode(random_bytes(12))
  let assert Ok(Nil) = albedo_file.make_directory(home)
  let assert Ok(Nil) =
    albedo_file.write(albedo_file.join(home, "creds.json"), <<
      "{\"accounts\":{\"opencode-go\":{\"type\":\"oauth\",\"access\":\"stale\",\"refresh\":\"refresh\",\"accountId\":\"example\",\"server\":\"not-a-url\"}}}":utf8,
    >>)
  let assert Ok(Nil) =
    albedo_file.write(albedo_file.join(home, "config.json"), <<
      "{\"model\":\"test\",\"extension\":\"opencode-go\",\"protocol\":\"chat_completions\"}",
    >>)
  let selected = accounts.select(home, "", "test", key_environment.empty())
  let assert Ok(Nil) = albedo_file.delete_tree(home)
  let assert Error(reason) = selected
  assert string.starts_with(reason, "could not reach endpoint")
  Nil
}

@external(erlang, "crypto", "strong_rand_bytes")
fn random_bytes(count: Int) -> BitArray
