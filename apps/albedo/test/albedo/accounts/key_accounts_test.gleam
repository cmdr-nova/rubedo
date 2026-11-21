//// Snapshot marking must be conditional on the credential actually used.
//// Provider requests cannot reliably isolate a stale snapshot from its write.

import albedo_file
import albedo_model as types
import albedo_sdk/key_accounts
import albedo_sdk/key_environment
import gleam/bit_array
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleeunit/should

const config =
  "{\"providers\":{\"p\":{\"extension\":\"openai\",\"accountIds\":[\"one\",\"two\"]}}}"

fn row(id: String, key: String, endpoint: String, label: String) -> String {
  "{\"type\":\"key\",\"_albedo_account_id\":\""
  <> id
  <> "\",\"apiKey\":\""
  <> key
  <> "\",\"endpoint\":\""
  <> endpoint
  <> "\",\"label\":\""
  <> label
  <> "\",\"extra\":\"preserved\"}"
}

fn creds(rows: String) -> String {
  "{\"accounts\":{\"openai\":" <> rows <> "},\"other\":\"preserved\"}"
}

fn setup() -> #(String, String, key_accounts.Profile) {
  let #(root, _, home) = fixture()
  let _ = write(home, "config.json", config)
  let _ =
    write(
      home,
      "creds.json",
      creds(
        "["
        <> row("one", "secret", "a", "old")
        <> ","
        <> row("two", "secret", "a", "other")
        <> "]",
      ),
    )
  #(
    root,
    home,
    key_accounts.Profile(home, "openai", "p", key_environment.empty()),
  )
}

pub fn stale_snapshot_rejects_changed_key_endpoint_and_deletion_test() -> Nil {
  let #(root, home, profile) = setup()
  let assert Ok([first, _]) = key_accounts.resolve(profile)
  let sibling = row("two", "secret", "a", "other")
  let replacements = [
    row("one", "changed", "a", "old"),
    row("one", "secret", "changed", "old"),
    "",
  ]
  replacements
  |> list.each(fn(replacement) {
    let rows = case replacement {
      "" -> "[" <> sibling <> "]"
      _ -> "[" <> replacement <> "," <> sibling <> "]"
    }
    let before = creds(rows)
    let _ = write(home, "creds.json", before)
    key_accounts.mark_limited(first, types.Brief) |> should.be_error
    read(home, "creds.json") |> should.equal(before)
  })
  cleanup(root)
}

pub fn rename_keeps_snapshot_label_and_marks_only_selected_identity_test() -> Nil {
  let #(root, home, profile) = setup()
  let assert Ok([first, _]) = key_accounts.resolve(profile)
  let _ =
    write(
      home,
      "creds.json",
      creds(
        "["
        <> row("one", "secret", "a", "renamed")
        <> ","
        <> row("two", "secret", "a", "other")
        <> "]",
      ),
    )
  let assert Ok(mark) = key_accounts.mark_limited(first, types.Brief)
  mark.account |> should.equal("old")
  mark.next |> should.equal("other")
  let contents = read(home, "creds.json")
  let assert Ok([first, sibling]) =
    json.parse(
      contents,
      decode.at(["accounts", "openai"], decode.list(saved_row())),
    )
  first
  |> should.equal(#("one", "secret", "a", "renamed", "preserved", first.5))
  should.be_true(first.5 > 0)
  sibling |> should.equal(#("two", "secret", "a", "other", "preserved", 0))
  json.parse(contents, decode.at(["other"], decode.string))
  |> should.equal(Ok("preserved"))
  cleanup(root)
}

pub fn sibling_label_that_is_not_text_names_it_by_identity_test() -> Nil {
  let #(root, home, profile) = setup()
  let assert Ok([first, _]) = key_accounts.resolve(profile)
  // A hand edit after resolution: the summary rereads siblings unvalidated.
  let _ =
    write(
      home,
      "creds.json",
      creds(
        "["
        <> row("one", "secret", "a", "old")
        <> ",{\"type\":\"key\",\"_albedo_account_id\":\"two\",\"apiKey\":\"secret\",\"endpoint\":\"a\",\"label\":42}]",
      ),
    )
  let assert Ok(mark) = key_accounts.mark_limited(first, types.Brief)
  mark.account |> should.equal("old")
  mark.next |> should.equal("two")
  cleanup(root)
}

pub fn singleton_keeps_shape_and_metadata_test() -> Nil {
  let #(root, _, home) = fixture()
  let _ =
    write(
      home,
      "config.json",
      "{\"providers\":{\"p\":{\"accountId\":\"one\"}}}",
    )
  let _ = write(home, "creds.json", creds(row("one", "secret", "a", "old")))
  let profile =
    key_accounts.Profile(home, "openai", "p", key_environment.empty())
  let assert Ok([account]) = key_accounts.resolve(profile)
  let assert Ok(_) = key_accounts.mark_limited(account, types.Lasting)
  let contents = read(home, "creds.json")
  let assert Ok(saved) =
    json.parse(contents, decode.at(["accounts", "openai"], saved_row()))
  saved |> should.equal(#("one", "secret", "a", "old", "preserved", saved.5))
  should.be_true(saved.5 > 0)
  json.parse(contents, decode.at(["other"], decode.string))
  |> should.equal(Ok("preserved"))
  cleanup(root)
}

pub fn malformed_selected_key_is_refused_test() -> Nil {
  let #(root, home, profile) = setup()
  key_accounts.select(profile, root) |> should.be_ok
  let _ =
    write(
      home,
      "creds.json",
      "{\"accounts\":{\"openai\":[{\"type\":\"key\",\"_albedo_account_id\":\"one\",\"apiKey\":123},{\"type\":\"key\",\"_albedo_account_id\":\"two\",\"apiKey\":\"valid\"}]}}",
    )
  key_accounts.select(profile, root) |> should.be_error
  cleanup(root)
}

pub fn inline_limit_survives_resolution_and_changed_inline_refuses_mark_test() -> Nil {
  let #(root, _, home) = fixture()
  let _ =
    write(
      home,
      "config.json",
      "{\"providers\":{\"p\":{\"apiKey\":\"inline-secret\"}}}",
    )
  let profile = key_accounts.Profile(home, root, "p", key_environment.empty())
  let assert Ok([account]) = key_accounts.resolve(profile)
  let assert Ok(_) = key_accounts.mark_limited(account, types.Brief)
  inline_is_limited(home, root, "p") |> should.be_true
  let _ =
    write(
      home,
      "config.json",
      "{\"providers\":{\"p\":{\"apiKey\":\"replacement\"}}}",
    )
  key_accounts.mark_limited(account, types.Brief) |> should.be_error
  cleanup(root)
}

@external(erlang, "albedo_skills_test_support", "fixture")
fn fixture() -> #(String, String, String)

@external(erlang, "albedo_skills_test_support", "write")
fn write(base: String, path: String, contents: String) -> String

@external(erlang, "albedo_skills_test_support", "cleanup")
fn cleanup(root: String) -> Nil

fn read(base: String, path: String) -> String {
  let assert Ok(bytes) = albedo_file.read(albedo_file.join(base, path))
  let assert Ok(contents) = bit_array.to_string(bytes)
  contents
}

fn inline_is_limited(home: String, store: String, profile: String) -> Bool {
  let assert Ok([account]) =
    key_accounts.resolve(key_accounts.Profile(
      home,
      store,
      profile,
      key_environment.empty(),
    ))
  key_accounts.limited(account)
}

fn saved_row() -> decode.Decoder(#(String, String, String, String, String, Int)) {
  use id <- decode.field("_albedo_account_id", decode.string)
  use key <- decode.field("apiKey", decode.string)
  use endpoint <- decode.field("endpoint", decode.string)
  use label <- decode.field("label", decode.string)
  use extra <- decode.field("extra", decode.string)
  use until <- decode.optional_field("limitedUntil", 0, decode.int)
  decode.success(#(id, key, endpoint, label, extra, until))
}
