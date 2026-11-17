// A refresh moves a stored token, so it is checked against a local token endpoint rather than a scripted model turn.
import albedo_sdk/credentials
import albedo_sdk/google_oauth
import gleam/dynamic/decode
import gleam/result
import gleam/string
import gleeunit/should

const stale =
  "{\"type\":\"oauth\",\"access\":\"old\",\"refresh\":\"r1\",\"expires\":0,\"email\":\"a@example.com\"}"

const other =
  "{\"type\":\"oauth\",\"access\":\"keep\",\"refresh\":\"r2\",\"expires\":0,\"email\":\"b@example.com\"}"

const fresh = "99999999999999"

/// The existing loopback fixture supplies only a private home and local URL.
pub fn refresh_saved(home: String, url: String) -> Result(String, String) {
  let decoder = {
    use tokens <- decode.then(google_oauth.decoder())
    use email <- decode.optional_field("email", "", decode.string)
    decode.success(#(tokens, email))
  }
  let assert Ok([account, ..]) =
    credentials.accounts(home, "google-colab", decoder)
  google_oauth.renew(
    google_oauth.App("Google Colab", "id", "secret", url),
    account,
    decoder,
    fn(value) {
      case value.1 {
        "" -> value.0.refresh
        email -> email
      }
    },
    fn(value) { value.0 },
    fn(value, tokens) { #(tokens, value.1) },
    fn(value) {
      case value.0.access != "" && value.0.refresh != "" {
        True -> Ok(Nil)
        False -> Error("invalid")
      }
    },
  )
  |> result.map(fn(value) { credentials.value(value).0.access })
}

fn accounts(items: List(String)) -> String {
  "[" <> string.join(items, ",") <> "]"
}

pub fn a_stale_account_is_refreshed_saved_and_the_others_left_alone_test() -> Nil {
  let #(result, stored, form) =
    refresh(accounts([stale, other]), #(
      200,
      "{\"access_token\":\"new\",\"expires_in\":3600}",
    ))
  result |> should.equal(Ok("new"))
  string.contains(stored, "\"access\":\"new\"") |> should.be_true
  string.contains(stored, "\"refresh\":\"r1\"") |> should.be_true
  string.contains(stored, "\"access\":\"keep\"") |> should.be_true
  string.contains(form, "grant_type=refresh_token") |> should.be_true
  string.contains(form, "refresh_token=r1") |> should.be_true
}

pub fn a_rotated_refresh_token_replaces_the_old_one_test() -> Nil {
  let #(_, stored, _) =
    refresh(accounts([stale]), #(
      200,
      "{\"access_token\":\"new\",\"refresh_token\":\"r9\",\"expires_in\":3600}",
    ))
  string.contains(stored, "\"refresh\":\"r9\"") |> should.be_true
  string.contains(stored, "r1") |> should.be_false
}

pub fn a_refused_refresh_keeps_the_account_and_marks_it_for_sign_in_test() -> Nil {
  let #(result, stored, _) =
    refresh(accounts([stale]), #(400, "{\"error\":\"invalid_grant\"}"))
  result
  |> should.equal(Error(
    "Google Colab sign-in was refused; run /login to sign in again",
  ))
  string.contains(stored, "\"access\":\"old\"") |> should.be_true
  string.contains(stored, "\"needsSignIn\":true") |> should.be_true
}

pub fn a_failed_refresh_keeps_the_account_unmarked_test() -> Nil {
  let #(result, stored, _) =
    refresh(accounts([stale]), #(500, "{\"error\":\"backend\"}"))
  result |> should.equal(Error("Google Colab token refresh failed (500)"))
  string.contains(stored, "\"access\":\"old\"") |> should.be_true
  string.contains(stored, "needsSignIn") |> should.be_false
}

pub fn an_account_without_a_refresh_token_is_invalid_test() -> Nil {
  let #(result, _, _) =
    refresh(
      accounts(["{\"type\":\"oauth\",\"access\":\"old\",\"expires\":0}"]),
      #(200, "{}"),
    )
  result |> should.equal(Error("invalid"))
}

pub fn malformed_expiry_is_retained_without_attempting_an_exchange_test() -> Nil {
  let #(result, stored, form) =
    refresh(
      accounts([
        string.replace(stale, "\"expires\":0", "\"expires\":\"invalid\""),
      ]),
      #(200, "{}"),
    )
  result |> should.be_error
  form |> should.equal("no request")
  string.contains(stored, "\"access\":\"old\"") |> should.be_true
}

pub fn colab_uses_the_selected_account_and_names_its_email_test() -> Nil {
  let selected =
    "{\"type\":\"oauth\",\"access\":\"second\",\"refresh\":\"r2\",\"expires\":"
    <> fresh
    <> ",\"email\":\"b@example.com\",\"selected\":true}"
  let first =
    "{\"type\":\"oauth\",\"access\":\"first\",\"refresh\":\"r1\",\"expires\":"
    <> fresh
    <> ",\"email\":\"a@example.com\"}"
  signed_in(accounts([first, selected]))
  |> should.equal(Ok(#("second", "b@example.com")))
  signed_in(accounts([first, first]))
  |> should.equal(Ok(#("first", "a@example.com")))
}

pub fn colab_with_no_account_says_to_sign_in_test() -> Nil {
  signed_in("[]")
  |> should.equal(Error(
    "Google Colab is not authenticated; run /login and add a Google Colab account",
  ))
}

@external(erlang, "albedo_google_oauth_test_support", "refresh")
fn refresh(
  accounts: String,
  answer: #(Int, String),
) -> #(Result(String, String), String, String)

@external(erlang, "albedo_google_oauth_test_support", "signed_in")
fn signed_in(accounts: String) -> Result(#(String, String), String)
