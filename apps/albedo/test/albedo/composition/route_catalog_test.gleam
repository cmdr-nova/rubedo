//// A route's model facts come from the provider that serves it, whatever
//// order the catalogs load in, and compaction weighs the images that route
//// sends rather than asking a catalog again.

import albedo/composition/extensions
import albedo/runtime
import albedo/session/session_fixture
import albedo_ext_snapcompact/extension as snapcompact
import albedo_model as types
import albedo_sdk/compaction
import albedo_sdk/extension
import gleam/bool
import gleam/list
import gleam/option.{None, Some}
import gleam/string

const model = "shared-model"

pub fn the_serving_provider_describes_its_model_in_any_load_order_test() -> Nil {
  use order <- list.each([[provider(), generic()], [generic(), provider()]])
  let #(host, upstream) = bound(order)
  let assert Some(info) = upstream.model_info
  assert info.provider == "fixture-provider"
  assert upstream.images.max_images == types.any_images.max_images
  runtime.stop(host)
}

pub fn snapcompact_folds_for_the_images_its_route_sends_test() -> Nil {
  let #(host, upstream) = bound([generic(), provider()])
  let history =
    list.flat_map(["first", "second", "third", "fourth"], fn(topic) {
      [
        types.User(topic <> " " <> string.repeat("q", 4000)),
        types.Assistant(topic <> " answer " <> string.repeat("a", 4000)),
      ]
    })
  let compact = fn(id: String, route: extension.Upstream) {
    session_fixture.create(host, id, "/tmp")
    let assert Ok(session) = runtime.open_session(host, id, "/tmp")
    let assert Ok(folded) =
      runtime.prepare_view_scoped(
        host,
        runtime.prepared(session),
        model,
        model,
        Some(route),
        "",
        fn(_) { Ok(compaction.Summary("text summary", False, None)) },
        history,
        True,
        fn(_) { Nil },
        compaction.unprojected,
        fn() { False },
        None,
        compaction.no_lifecycle,
      )
    folded.inputs
  }
  let assert [types.UserImage(_, [_, ..]), ..] = compact("visual", upstream)
  let text_only =
    extension.Upstream(
      ..upstream,
      images: types.ImageLimits(..upstream.images, max_images: Some(0)),
    )
  let assert [types.User(summary), ..] = compact("text", text_only)
  assert string.contains(summary, "text summary")
  runtime.stop(host)
}

/// The upstream `runtime.upstream` binds for a profile of the fixture
/// provider, with `catalogs` loaded in that order.
fn bound(
  catalogs: List(extension.Extension),
) -> #(runtime.Runtime, extension.Upstream) {
  let loaded =
    list.append(catalogs, [snapcompact.memory(), snapcompact.extension()])
  let assert Ok(host) =
    runtime.start_with_config(
      ":memory:",
      extensions.Config(loaded, list.map(loaded, fn(item) { item.name })),
    )
  session_fixture.initialise(host)
  let assert Ok(upstream) =
    runtime.upstream(
      host,
      "",
      "/tmp",
      "",
      "fixture-provider",
      model,
      types.Responses,
      None,
      False,
      None,
    )
  #(host, upstream)
}

/// A catalog that lists every model as reading text only.
fn generic() -> extension.Extension {
  catalog("fixture-catalog", ["text"])
}

/// A provider whose own catalog says its model reads images.
fn provider() -> extension.Extension {
  let own = catalog("fixture-provider", ["text", "image"])
  extension.Extension(..own, plugins: [
    extension.ModelProviderPlugin(extension.ModelProvider(
      own.name,
      fn(context) {
        use <- bool.guard(context.provider != own.name, None)
        Some(
          Ok(extension.Upstream(
            endpoint: "https://fixture.invalid",
            protocol: types.Responses,
            stream: fn(_, _) { Error(types.Cancelled) },
            explain: fn(_) { None },
            account: fn() { None },
            cache_marks: fn(_) { [] },
            images: types.any_images,
            output: extension.NoCeiling,
            resolved_effort: None,
            model_info: None,
            count: None,
            files: None,
          )),
        )
      },
      None,
    )),
    ..own.plugins
  ])
}

fn catalog(name: String, modalities: List(String)) -> extension.Extension {
  extension.Extension(
    name,
    "a catalog fixture",
    [],
    [
      extension.ModelsPlugin(extension.ModelCatalog(
        fn(id, _) {
          Some(
            extension.ModelInfo(
              ..extension.blank_model(id, name),
              context_tokens: Some(100_000),
              input_modalities: modalities,
            ),
          )
        },
        fn(_, _, _) { extension.Unlisted },
        None,
      )),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}
