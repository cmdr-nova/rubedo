//// Anthropic's authenticated endpoint cannot use the E2E loopback provider.
//// These fixtures catch forgiving upstream parsing and cache compatibility bugs.

import albedo/harness/extensions/claude/catalog
import albedo/harness/sdk/extension
import albedo/openai_api
import albedo/openai_api/types
import gleam/dynamic
import gleam/dynamic/decode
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
    let base = openai_api.request(model.id, [])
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

@external(erlang, "albedo_claude_catalog_test_support", "temporary_home")
fn temporary_home() -> String

@external(erlang, "albedo_claude_catalog_test_support", "cache_permissions")
fn cache_permissions(home: String) -> Int

@external(erlang, "albedo_claude_catalog_test_support", "block_cache")
fn block_cache(home: String) -> Nil

@external(erlang, "albedo_claude_catalog_test_support", "cleanup")
fn cleanup(home: String) -> Nil
