//// Anthropic's authenticated endpoint cannot use the E2E loopback provider.
//// These fixtures catch forgiving upstream parsing and cache compatibility bugs.

import albedo_bytes/ids
import albedo_ext_claude/accounts
import albedo_ext_claude/catalog
import albedo_file
import albedo_file/info
import albedo_model as types
import albedo_openai
import albedo_sdk/extension
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/option.{None, Some}
import gleeunit/should

fn upstream() -> List(dynamic.Dynamic) {
  let assert Ok(rows) =
    json.parse(
      "[
      {\"id\":\"claude-fixture\",\"display_name\":\"Claude Fixture\",\"max_input_tokens\":200000,\"max_tokens\":64000,
       \"capabilities\":{\"image_input\":{\"supported\":true},\"effort\":{
         \"supported\":true,\"zeta\":{\"supported\":true},\"high\":{\"supported\":true},
         \"minimal\":{\"supported\":true},\"alpha\":{\"supported\":true},
         \"xhigh\":{\"supported\":true},\"medium\":{\"supported\":true},
         \"max\":{\"supported\":true},\"low\":{\"supported\":true},
         \"disabled\":{\"supported\":false},\"malformed\":{\"supported\":\"true\"}}}},
      {\"id\":\"\"},{\"id\":7},null,
      {\"id\":\"claude-fixture\",\"max_input_tokens\":-1,\"max_tokens\":\"100\",
       \"capabilities\":{\"image_input\":true,\"effort\":{\"supported\":false,\"high\":{\"supported\":true}}}},
      {\"id\":\"claude-last\",\"max_input_tokens\":1.5,\"capabilities\":[]}
    ]",
      decode.list(decode.dynamic),
    )
  rows
}

pub fn upstream_normalization_keeps_valid_order_duplicates_and_typed_facts_test() -> Nil {
  catalog.normalize(upstream())
  |> should.equal([
    catalog.Model(
      "claude-fixture",
      Some(200_000),
      Some(64_000),
      True,
      [
        types.Minimal,
        types.Low,
        types.Medium,
        types.High,
        types.XHigh,
        types.Max,
      ],
      Some("Claude Fixture"),
    ),
    catalog.Model("claude-fixture", None, None, False, [], None),
    catalog.Model("claude-last", None, None, False, [], None),
  ])
}

/// A request asks for any level; the one sent is the nearest the models API
/// lists for the model, never stepping down to none.
pub fn an_effort_goes_out_as_the_nearest_listed_level_test() -> Nil {
  let assert Ok([row]) =
    json.parse(
      "[{\"id\":\"claude-fixture\",\"capabilities\":{\"effort\":{\"supported\":true,\"low\":{\"supported\":true},\"high\":{\"supported\":true},\"max\":{\"supported\":true}}}}]",
      decode.list(decode.dynamic),
    )
  let assert [model] = catalog.normalize([row])
  let info =
    extension.ModelInfo(
      ..extension.blank_model(model.id, "claude"),
      efforts: model.efforts,
    )
  let sent = fn(effort) {
    let base = albedo_openai.request(model.id, [])
    types.Request(
      ..base,
      options: types.Options(..base.options, effort: Some(effort)),
    )
    |> extension.within_listed_efforts(Some(info))
    |> fn(request) { request.options.effort }
  }
  assert sent(types.Medium) == Some(types.Low)
  assert sent(types.XHigh) == Some(types.High)
  assert sent(types.Max) == Some(types.Max)
  assert sent(types.NoReasoning) == Some(types.Low)
}

pub fn normalized_upstream_saves_a_readable_private_cache_test() -> Nil {
  let home = temporary_home()
  let models = catalog.normalize(upstream())
  catalog.save(home, models) |> should.equal(Ok(Nil))
  catalog.models(home) |> should.equal(models)
  cache_permissions(home) |> should.equal(0o600)
  catalog.save(home, []) |> should.equal(Ok(Nil))
  catalog.models(home) |> should.equal([])
  cleanup(home)
}

pub fn cache_write_failure_keeps_the_existing_error_test() -> Nil {
  let home = temporary_home()
  block_cache(home)
  catalog.save(home, catalog.normalize(upstream()))
  |> should.equal(Error("could not save the Claude model list"))
  cleanup(home)
}

fn temporary_home() -> String {
  let home =
    albedo_file.join(
      "/tmp",
      "albedo-claude-catalog-" <> int.to_string(ids.unique_int()),
    )
  assert file_make_dir(home) == ok()
  home
}

/// The permission bits of the saved model list.
fn cache_permissions(home: String) -> Int {
  let assert Ok(info) = info.read(albedo_file.join(home, "claude-models.json"))
  int.bitwise_and(info.mode, 0o777)
}

/// A directory where the model list goes, so saving it fails.
fn block_cache(home: String) -> Nil {
  assert file_make_dir(albedo_file.join(home, "claude-models.json")) == ok()
}

fn cleanup(home: String) -> Nil {
  assert del_dir_r(home) == ok()
}

@external(erlang, "file", "make_dir")
fn file_make_dir(path: String) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic

fn ok() -> Dynamic {
  atom.to_dynamic(atom.create("ok"))
}

pub fn a_profile_is_fetched_once_for_the_same_access_token_test() -> Nil {
  let access = ids.random_hex(16)
  let requests = process.new_subject()
  let fetch = fn() {
    process.send(requests, Nil)
    Ok(<<"{\"account\":{\"uuid\":\"00000000-0000-0000-0000-000000000000\"}}">>)
  }
  let first = accounts.subscriber_with(access, fetch)
  assert first.account == Some("00000000-0000-0000-0000-000000000000")
  assert accounts.subscriber_with(access, fetch) == first
  assert process.receive(requests, 0) == Ok(Nil)
  assert process.receive(requests, 0) == Error(Nil)
  Nil
}
