//// Copilot session tokens minted from a GitHub token. The defects: minting on
//// every turn or catalog read, reusing a session GitHub rejected, reading
//// `expires_at` seconds as milliseconds (or the reverse), and reusing a
//// session up to its last instant instead of refreshing a minute early.

import albedo_ext_github_copilot/accounts.{Session}
import gleam/int

const now = 1_800_000_000_000

pub fn a_session_lasts_until_a_minute_before_github_says_test() -> Nil {
  // `refresh_in` wins, a minute early, but never under a second.
  assert accounts.session_until(now, 1500, 0) == now + 1_440_000
  assert accounts.session_until(now, 30, now / 1000 + 9999) == now + 1000
  // `expires_at` in seconds or in milliseconds names the same instant.
  let at = now + 600_000
  assert accounts.session_until(now, 0, at / 1000) == at - 60_000
  assert accounts.session_until(now, 0, at) == at - 60_000
  // A past expiry is not reused, and none named lasts 24 minutes.
  assert accounts.session_until(now, 0, now / 1000 - 10) == now
  assert accounts.session_until(now, 0, 0) == now + 1_440_000
}

/// One mint serves every use until the session is rejected; then the next
/// use mints again.
pub fn a_minted_session_is_reused_until_rejected_test() -> Nil {
  let github = "gho_" <> int.to_string(int.absolute_value(unique_integer()))
  let _ = put("mints", 0)
  let mint = fn(token) {
    let _ = put("mints", get("mints") + 1)
    let session = Session("copilot-" <> token, "https://api.example")
    accounts.remember(token, session, now * 2)
    Ok(session)
  }
  let assert Ok(first) = accounts.token_with(github, mint)
  let assert Ok(again) = accounts.token_with(github, mint)
  assert again == first
  assert get("mints") == 1
  accounts.forget(github)
  let assert Ok(_) = accounts.token_with(github, mint)
  assert get("mints") == 2
  let assert Error(_) = accounts.token_with("", mint)
  assert get("mints") == 2
  accounts.forget(github)
}

@external(erlang, "erlang", "put")
fn put(key: String, value: Int) -> a

@external(erlang, "erlang", "get")
fn get(key: String) -> Int

@external(erlang, "erlang", "unique_integer")
fn unique_integer() -> Int
