// Hermetic saved-profile and credential-process fixtures cover the boundary
// that a loopback provider cannot exercise under the fixed AWS host policy.

import albedo/daemon/session_provider
import albedo/harness/extensions/bedrock/extension as bedrock
import albedo/harness/extensions/bedrock/reasoning
import albedo/harness/runtime
import albedo/harness/sdk/extension as harness
import albedo/harness/sdk/key_environment
import albedo/harness/sdk/store
import albedo/openai_api/types
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

pub fn saved_profile_catalog_and_auth_preflight_test() -> Nil {
  assert fixtures()
}

pub fn verify(home: String, helper_calls: fn() -> Int) -> Nil {
  let model = "anthropic.claude-opus-4-6-v1"
  let generic = ["minimal", "low", "high", "invented"]
  let catalog =
    harness.Extension(
      "fixture-catalog",
      "disputed model efforts",
      [],
      [
        harness.ModelsPlugin(harness.ModelCatalog(
          fn(id, _) {
            Some(
              harness.ModelInfo(
                ..harness.blank_model(id, "bedrock"),
                context_tokens: Some(123_456),
                efforts: generic,
              ),
            )
          },
          fn(_, _, _) { harness.Local([model, "unknown-model"]) },
          None,
        )),
      ],
      harness.no_initialise,
      tables: [],
      reads: [],
      uses: [],
    )
  // Bedrock's profile rules alone, so its provider never answers the catalog.
  let rules =
    harness.Extension(
      "bedrock",
      "Bedrock profile rules",
      [],
      [harness.ProfileModelPlugin(bedrock.profile_model())],
      harness.no_initialise,
      tables: [],
      reads: [],
      uses: [],
    )
  let assert Ok(host) =
    runtime.start_with_extensions(home <> "/catalog.db", [catalog, rules])
  assert runtime.profile_effort_override(host, home, "converse", model)
    == Some(reasoning.efforts(model))
  assert session_provider.model_efforts(host, home, "converse", model)
    == ["low", "medium", "high", "max"]
  list.each(
    [
      "unknown-model",
      "anthropic.claude-sonnet-4-5-20250929-v1:0",
      "arn:aws:bedrock:us-east-1:123456789012:application-inference-profile/anthropic.claude-opus-4-6-v1",
    ],
    fn(id) {
      assert runtime.profile_effort_override(host, home, "converse", id)
        == Some([])
      assert session_provider.model_efforts(host, home, "converse", id) == []
    },
  )
  list.each(["messages", "legacy", "other", "missing"], fn(profile) {
    assert runtime.profile_effort_override(host, home, profile, model) == None
    assert session_provider.model_efforts(host, home, profile, model) == generic
  })
  assert runtime.profile_effort_override(host, home, "invalid", model)
    == Some([])
  assert session_provider.model_efforts(host, home, "invalid", model) == []
  let assert Some(info) =
    harness.model_info(runtime.global(host) |> unwrap_extensions, model, None)
  assert info.context_tokens == Some(123_456)
  assert info.efforts == generic
  assert helper_calls() == 0
  runtime.stop(host)

  let converse = upstream(home, "converse")
  assert helper_calls() == 0
  list.each(
    [
      #("unknown-model", "high"),
      #("anthropic.claude-opus-4-6-v1", "xhigh"),
      #("amazon.nova-2-lite-v1:0", "max"),
      #(
        "arn:aws:bedrock:us-east-1:123456789012:application-inference-profile/opaque",
        "high",
      ),
    ],
    fn(pair) {
      let assert Error(types.Unsupported(_)) =
        converse.stream(request(pair.0, Some(pair.1)), fn(_) { types.Continue })
      assert helper_calls() == 0
    },
  )
  let assert Error(types.InvalidRequest(_)) =
    converse.stream(request("", Some("high")), fn(_) { types.Continue })
  let assert Error(types.InvalidRequest(_)) =
    converse.stream(
      types.Request(
        ..request(model, Some("high")),
        options: types.Options(
          ..types.defaults,
          effort: Some("high"),
          temperature: Some(0.7),
        ),
      ),
      fn(_) { types.Continue },
    )
  assert helper_calls() == 0
  // Invalid documented sampling policies and malformed ARN identities fail
  // before the native credential boundary, not only in the pure encoder.
  list.each(
    [
      "arn:aws:bedrock:!::foundation-model/anthropic.claude-opus-4-6-v1",
      "arn:aws:bedrock:US-EAST-1::foundation-model/anthropic.claude-opus-4-6-v1",
      "arn:aws:bedrock:aaaaaaaaaaaaaaaaaaaaa::foundation-model/anthropic.claude-opus-4-6-v1",
      "arn:aws:bedrock:!:123456789012:inference-profile/us.anthropic.claude-opus-4-6-v1",
    ],
    fn(id) {
      assert bedrock.profile_model().efforts(home, "converse", id) == Some([])
      let assert Error(types.Unsupported(_)) =
        converse.stream(request(id, Some("low")), fn(_) { types.Continue })
      assert helper_calls() == 0
    },
  )
  list.each(
    [
      "anthropic.claude-fable-5",
      "anthropic.claude-fable-5-1",
      "anthropic.claude-mythos-5-1",
    ],
    fn(id) {
      let configured = request(id, Some("low"))
      let assert Error(types.InvalidRequest(_)) =
        converse.stream(
          types.Request(
            ..configured,
            options: types.Options(..configured.options, temperature: Some(0.7)),
          ),
          fn(_) { types.Continue },
        )
      assert helper_calls() == 0
    },
  )
  // Supported or absent effort reaches auth, but our helper fails before HTTP.
  list.each([Some("medium"), None], fn(effort) {
    let assert Error(types.InvalidRequest(message)) =
      converse.stream(request(model, effort), fn(_) { types.Continue })
    assert string.contains(message, "Bedrock credentials missing")
  })
  assert helper_calls() == 2
  // Messages keeps the legacy auth-first order for an invalid body/model.
  let assert Error(types.InvalidRequest(message)) =
    upstream(home, "messages").stream(
      request("not-claude", Some("invalid")),
      fn(_) { types.Continue },
    )
  assert string.contains(message, "Bedrock credentials missing")
  assert helper_calls() == 3
  Nil
}

fn unwrap_extensions(
  outcome: Result(List(harness.Extension), String),
) -> List(harness.Extension) {
  let assert Ok(extensions) = outcome
  extensions
}

fn upstream(home: String, profile: String) -> harness.Upstream {
  let assert Ok(provider) =
    list.find_map(bedrock.extension().plugins, fn(plugin) {
      case plugin {
        harness.ModelProviderPlugin(provider) -> Ok(provider)
        _ -> Error(Nil)
      }
    })
  let assert Ok(ledger) = store.start(":memory:", "")
  let assert Some(Ok(upstream)) =
    provider.resolve(harness.ModelContext(
      home,
      "fixture-session",
      profile,
      "bedrock",
      "anthropic.claude-opus-4-6-v1",
      types.ChatCompletions,
      None,
      False,
      None,
      key_environment.empty(),
      harness.unscoped(ledger),
    ))
  store.close(ledger)
  upstream
}

fn request(model: String, effort: Option(String)) -> types.Request {
  types.Request(
    model,
    None,
    [types.User("hello")],
    [],
    Some(100),
    types.Options(..types.defaults, effort: effort),
  )
}

@external(erlang, "albedo_bedrock_effort_catalog_test_support", "fixtures")
fn fixtures() -> Bool
