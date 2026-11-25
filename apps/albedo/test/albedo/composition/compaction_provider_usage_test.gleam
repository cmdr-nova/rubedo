//// The visual trigger is hard to isolate end to end: rendering a due archive
//// requires the optional native renderer. Projecting tests the decision itself.

import albedo/composition/extensions
import albedo/runtime
import albedo/session/session_fixture
import albedo_ext_snapcompact/extension as snapcompact
import albedo_model as types
import albedo_model/size
import albedo_sdk/compaction
import albedo_sdk/extension
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit/should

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
      None,
      Some(20_000),
      False,
      fn(_) { Ok(compaction.Summary("summary", False, None)) },
      fn(history) { Ok(compaction.Prior([], history)) },
      types.any_images,
      fn(_) { Nil },
      compaction.unprojected,
      fn() { False },
      None,
      extension.unscoped(runtime.ledger(host)),
      compaction.estimated_sizing(
        size.Route("", "model", size.by_bytes),
        "",
        [],
      ),
    )
  let large =
    list.map([1, 2, 3], fn(_) { types.User(string.repeat("x", 40_000)) })
  let small =
    list.map([1, 2, 3], fn(_) { types.User(string.repeat("x", 4000)) })
  // Without provider numbers the estimate decides, and says so.
  let assert Ok(fallback) = strategy.project(context, large)
  fallback.due |> should.be_true
  let assert Some(fallback_observation) = fallback.observation
  let assert Some(estimate) = fallback_observation.size
  { estimate.estimated > 0 } |> should.be_true
  estimate.measured |> should.equal(0)
  // A provider count decides over the estimate either way.
  let assert Ok(quiet) = strategy.project(counted(context, 1), large)
  quiet.due |> should.be_false
  let assert Some(observation) = quiet.observation
  observation.size |> should.equal(Some(size.Total(1, True, 0, None)))
  let assert Ok(due) = strategy.project(counted(context, 16_000), small)
  due.due |> should.be_true
  let assert Some(high_observation) = due.observation
  high_observation.size |> should.equal(Some(size.Total(16_000, True, 0, None)))
  // No rolling extension is installed. Snapcompact's text route must still
  // reach the fallback table that snapcompact-memory set up.
  let text_only =
    compaction.Context(
      ..context,
      images: types.ImageLimits(..context.images, max_images: Some(0)),
      storage: extension.session_storage_of(
        snap,
        runtime.ledger(host),
        context.session,
      ),
    )
  let assert Ok(_) = strategy.project(text_only, small)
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
