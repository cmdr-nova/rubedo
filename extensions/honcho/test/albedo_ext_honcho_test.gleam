import albedo_ext_honcho
import albedo_ext_honcho/generated/sql/ledger_sql as sql
import albedo_ext_honcho/ledger
import albedo_ext_honcho/oauth
import albedo_ext_honcho/sign_in
import albedo_sdk/follow
import albedo_sdk/worktree
import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit
import sqlight

pub fn main() -> Nil {
  gleeunit.main()
}

fn grant(expires_at: Int) -> oauth.Grant {
  oauth.Grant("hch-rt-old", expires_at, "hermes-agent", "", "write", "Bearer")
}

pub fn oauth_decoder_reads_a_hermes_shaped_credential_test() -> Nil {
  let saved =
    dynamic.properties([
      #(dynamic.string("apiKey"), dynamic.string("hch-at-old")),
      #(
        dynamic.string("oauth"),
        dynamic.properties([
          #(dynamic.string("refreshToken"), dynamic.string("hch-rt-old")),
          #(dynamic.string("expiresAt"), dynamic.int(2000)),
          #(dynamic.string("clientId"), dynamic.string("hermes-agent")),
          #(
            dynamic.string("tokenEndpoint"),
            dynamic.string("https://api.honcho.dev/oauth/token"),
          ),
          #(dynamic.string("scope"), dynamic.string("write")),
          #(dynamic.string("tokenType"), dynamic.string("Bearer")),
        ]),
      ),
    ])
  let assert Ok(stored) = decode.run(saved, oauth.decoder())
  let assert "hch-at-old" = stored.access
  let assert Some(saved_grant) = stored.grant
  let assert "hch-rt-old" = saved_grant.refresh_token
  let assert 2000 = saved_grant.expires_at
  let assert "https://api.honcho.dev/oauth/token" = saved_grant.token_endpoint
  Nil
}

pub fn oauth_granted_builds_a_refreshable_credential_test() -> Nil {
  let tokens =
    dict.from_list([
      #("access_token", dynamic.string("hch-at-new")),
      #("refresh_token", dynamic.string("hch-rt-new")),
      #("expires_in", dynamic.int(3600)),
    ])
  let assert Ok(stored) =
    oauth.granted(
      tokens,
      "hermes-agent",
      "https://api.honcho.dev/oauth/token",
      5000,
    )
  let assert "hch-at-new" = stored.access
  let assert Some(saved_grant) = stored.grant
  let assert 8600 = saved_grant.expires_at
  let assert "https://api.honcho.dev/oauth/token" = saved_grant.token_endpoint

  // The encoded credential decodes back to the same grant.
  let assert Ok(round_trip) =
    decode.run(oauth.encode(stored) |> to_dynamic, oauth.decoder())
  let assert Some(round_trip_grant) = round_trip.grant
  let assert "hch-rt-new" = round_trip_grant.refresh_token

  // A sign-in without a refresh token does not complete.
  let assert Error(_) =
    oauth.granted(
      dict.from_list([#("access_token", dynamic.string("hch-at-new"))]),
      "hermes-agent",
      "https://api.honcho.dev/oauth/token",
      5000,
    )
  Nil
}

pub fn sign_in_is_a_listed_service_login_test() -> Nil {
  let login = sign_in.login()
  let assert "honcho" = login.provider
  let assert "honcho" = login.store
  // The credential a sign-in saves carries a stable account identity, so
  // signing in again replaces the same account.
  let credential =
    dynamic.properties([
      #(dynamic.string("apiKey"), dynamic.string("hch-at-new")),
    ])
  let account = login.account(credential)
  let assert "honcho" = account.id
  let assert "Honcho" = account.label
  Nil
}

pub fn oauth_patch_carries_the_rotated_grant_test() -> Nil {
  let stored =
    oauth.Stored(
      "hch-at-new",
      Some(oauth.Grant(
        "hch-rt-new",
        8600,
        "hermes-agent",
        "https://api.honcho.dev/oauth/token",
        "write",
        "Bearer",
      )),
    )
  let text = json.to_string(oauth.patch(stored))
  let assert True = string.contains(text, "hch-at-new")
  let assert True = string.contains(text, "hch-rt-new")
  let assert True = string.contains(text, "8600")
  Nil
}

fn to_dynamic(values: dict.Dict(String, dynamic.Dynamic)) -> dynamic.Dynamic {
  values
  |> dict.to_list
  |> list.map(fn(entry) { #(dynamic.string(entry.0), entry.1) })
  |> dynamic.properties
}

pub fn oauth_freshness_uses_the_expiry_skew_test() -> Nil {
  let assert True = oauth.fresh("hch-at-a", grant(1000), 800)
  let assert False = oauth.fresh("hch-at-a", grant(1000), 900)
  let assert False = oauth.fresh("", grant(1000), 800)
  Nil
}

pub fn oauth_renewed_rotates_and_keeps_the_grant_test() -> Nil {
  let stored = oauth.Stored("hch-at-old", Some(grant(1000)))
  let body =
    json.object([
      #("access_token", json.string("hch-at-new")),
      #("refresh_token", json.string("hch-rt-new")),
      #("expires_in", json.int(3600)),
    ])
    |> json.to_string
  let assert Ok(next) = oauth.renewed(stored, <<body:utf8>>, 5000)
  let assert "hch-at-new" = next.access
  let assert Some(next_grant) = next.grant
  let assert "hch-rt-new" = next_grant.refresh_token
  let assert 8600 = next_grant.expires_at
  let assert "hermes-agent" = next_grant.client_id

  // A response without a new refresh token keeps the saved one.
  let kept =
    json.object([#("access_token", json.string("hch-at-next"))])
    |> json.to_string
  let assert Ok(next) = oauth.renewed(stored, <<kept:utf8>>, 5000)
  let assert Some(next_grant) = next.grant
  let assert "hch-rt-old" = next_grant.refresh_token
  let assert 8600 = next_grant.expires_at

  let assert Error(_) = oauth.renewed(stored, <<"not json":utf8>>, 5000)
  let assert Error(_) =
    oauth.renewed(oauth.Stored("hch-at-old", None), <<body:utf8>>, 5000)
  Nil
}

pub fn rewind_trims_the_queue_and_preserves_remote_receipts_test() -> Nil {
  use db <- sqlight.with_connection(":memory:")
  let assert Ok(_) =
    sqlight.exec(
      "CREATE TABLE sessions(id TEXT PRIMARY KEY); INSERT INTO sessions VALUES('s')",
      db,
    )
  let assert Ok(_) = sql.initialise(db)
  let assert Ok(_) =
    sql.bind(
      db,
      "s",
      "grant",
      "endpoint",
      "workspace",
      "human",
      "assistant",
      "remote",
      0,
      0,
    )
  let assert Ok(_) = sql.enqueue(db, "s", 2, 0, "human", "kept", "one", None)
  let assert Ok(_) = sql.enqueue(db, "s", 4, 0, "human", "cut", "two", None)
  let assert Ok(_) = sql.record_receipt(db, "s", 3, 0, "sent", "accepted")

  let assert Ok(_) =
    ledger.follow(
      follow.Context(db, worktree.no_origins()),
      follow.Truncated("s", 2),
    )
  let assert Ok([2]) =
    sqlight.query(
      "SELECT seq FROM honcho_outbox",
      db,
      [],
      decode.at([0], decode.int),
    )
  let assert Ok(["accepted"]) =
    sqlight.query(
      "SELECT receipt FROM honcho_receipts",
      db,
      [],
      decode.at([0], decode.string),
    )
  Nil
}

pub fn recall_note_elides_only_the_leading_timestamp_minute_test() -> Nil {
  let stamp = "[2026-11-25 23:31:53]"
  let repeated = " (stated on 2026-11-25 at 23:31)"
  let different = " (stated on 2026-11-25 at 03:34)"
  let next_day = " (stated on 2026-11-26 at 23:31)"
  let untouched = [
    stamp <> " discussed a test" <> different,
    stamp <> " discussed a test" <> next_day,
    "in a transcript: " <> stamp <> " a test" <> repeated,
    stamp <> " a test" <> repeated <> " then another",
  ]
  let input =
    string.join(
      [
        "## Explicit Observations",
        stamp <> " a test" <> repeated,
        "2. " <> stamp <> " a deuxième test" <> repeated <> ".",
        ..untouched
      ],
      "\r\n",
    )
  assert albedo_ext_honcho.recall_note(input)
    == string.join(
      [
        "## Explicit Observations",
        stamp <> " a test",
        "2. " <> stamp <> " a deuxième test.",
        ..untouched
      ],
      "\r\n",
    )
}
