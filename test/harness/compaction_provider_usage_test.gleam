//// The visual trigger is hard to isolate end to end: rendering a due archive
//// requires the optional native renderer. Projecting tests the decision itself.

import albedo/harness/compaction
import albedo/harness/extensions
import albedo/harness/extensions/snapcompact/extension as snapcompact
import albedo/harness/runtime
import albedo/harness/sdk/extension
import albedo/harness/size
import albedo/openai_api/types
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit/should
import harness/session_fixture

pub fn visual_trigger_prefers_provider_count_test() -> Nil {
  let snap = snapcompact.extension()
  let assert Ok(host) =
    runtime.start_with_config(
      ":memory:",
      extensions.Config([snapcompact.memory(), snap], [
        "snapcompact-memory",
        "snapcompact",
      ]),
    )
  session_fixture.initialise(host)
  session_fixture.create(host, "visual-usage", "/tmp")
  let assert [strategy] =
    list.filter_map(snap.plugins, fn(plugin) {
      case plugin {
        extension.CompactionPlugin(strategy) -> Ok(strategy)
        _ -> Error(Nil)
      }
    })
  let context =
    compaction.Context(
      "visual-usage",
      "model",
      "model",
      123,
      None,
      Some(20_000),
      False,
      fn(_) { Ok(compaction.Summary("summary", False, None)) },
      fn(history) { Ok(compaction.Prior([], history)) },
      Some(compaction.Reader("provider", ["image"])),
      types.any_images,
      None,
      fn(_) { Nil },
      compaction.unprojected,
      fn() { False },
      None,
      extension.unscoped(runtime.ledger(host)),
      compaction.estimated_sizing(size.Route("", "model"), "", []),
    )
  let large =
    list.map([1, 2, 3], fn(_) { types.User(string.repeat("x", 40_000)) })
  let small =
    list.map([1, 2, 3], fn(_) { types.User(string.repeat("x", 4000)) })
  // Without provider numbers the estimate decides, and says so.
  let assert Ok(fallback) = strategy.project(context, large)
  fallback.due |> should.be_true
  let assert Some(fallback_observation) = fallback.observation
  let assert Some(method) = fallback_observation.estimate_method
  string.contains(method, "estimated") |> should.be_true
  // A provider count decides over the estimate either way.
  let assert Ok(quiet) = strategy.project(counted(context, 1), large)
  quiet.due |> should.be_false
  let assert Some(observation) = quiet.observation
  observation.estimated_input_tokens |> should.equal(Some(1))
  let assert Some(method) = observation.estimate_method
  string.contains(method, "counted by the provider") |> should.be_true
  let assert Ok(due) = strategy.project(counted(context, 16_000), small)
  due.due |> should.be_true
  let assert Some(high_observation) = due.observation
  high_observation.estimated_input_tokens |> should.equal(Some(16_000))
  runtime.stop(host)
}

/// `context` with every request counted at `tokens` by the provider.
fn counted(context: compaction.Context, tokens: Int) -> compaction.Context {
  compaction.Context(
    ..context,
    sizing: compaction.Sizing(..context.sizing, request: fn(_) {
      size.total([size.Measured(tokens, size.CountEndpoint)])
    }),
  )
}
