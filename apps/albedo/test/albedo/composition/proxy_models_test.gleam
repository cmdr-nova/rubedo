//// The proxy lists each model with the input modalities its catalog knows,
//// under `architecture`, so OpenAI-compatible clients send images to a model
//// that reads them. A model no catalog knows has no `architecture`, and the
//// client keeps its own fallback.

import albedo/kernel/jobs
import albedo/runtime
import albedo/session/inbox
import albedo/support/scratch
import albedo/workspace/locations
import albedo/workspace/worktree
import albedo_ext_proxy/extension as proxy
import albedo_sdk/command
import albedo_sdk/extension
import albedo_sdk/session_control
import gleam/bit_array
import gleam/bytes_tree
import gleam/dict
import gleam/dynamic/decode
import gleam/http
import gleam/http/request
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import mist

const seeing = "seeing"

const unknown = "unknown-to-every-catalog"

pub fn listing_names_input_modalities_the_catalog_knows_test() -> Nil {
  let home = scratch.directory("proxy-models-")
  let _ =
    scratch.write(
      home,
      "config.json",
      "{\"accountsVersion\":2,\"providers\":{"
        <> profile("p", seeing)
        <> ","
        <> profile("q", unknown)
        <> "}}",
    )
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [catalog()])
  let daemon = daemon(home, host)

  let assert Ok(listed) =
    json.parse(get(daemon, ["v1", "models"]), {
      use data <- decode.field("data", decode.list(model()))
      decode.success(data)
    })
  assert list.key_find(listed, "p/" <> seeing) == Ok(Some(["text", "image"]))
  assert list.key_find(listed, "q/" <> unknown) == Ok(None)

  assert json.parse(get(daemon, ["v1", "models", "q", seeing]), model())
    == Ok(#("q/" <> seeing, Some(["text", "image"])))
  assert json.parse(get(daemon, ["v1", "models", "p", unknown]), model())
    == Ok(#("p/" <> unknown, None))
  runtime.stop(host)
  scratch.cleanup(home)
}

/// A saved profile `name` with no endpoint of its own, whose model is `model`.
fn profile(name: String, model: String) -> String {
  "\""
  <> name
  <> "\":{\"extension\":\"openai\",\"model\":\""
  <> model
  <> "\",\"protocol\":\"chat_completions\"}"
}

/// An entry's id and its `architecture.input_modalities`, checking that the
/// proxy writes `text` as the only output beside them.
fn model() -> decode.Decoder(#(String, option.Option(List(String)))) {
  use id <- decode.field("id", decode.string)
  use inputs <- decode.optional_field(
    "architecture",
    None,
    decode.optional({
      use inputs <- decode.field("input_modalities", decode.list(decode.string))
      use outputs <- decode.field(
        "output_modalities",
        decode.list(decode.string),
      )
      case outputs {
        ["text"] -> decode.success(inputs)
        _ -> decode.failure(inputs, "text output")
      }
    }),
  )
  decode.success(#(id, inputs))
}

fn get(daemon: extension.Daemon, path: List(String)) -> String {
  let assert Ok(service) = extension.service([proxy.extension()], "proxy")
  let req =
    request.new()
    |> request.set_method(http.Get)
    |> request.set_body(<<>>)
  let response =
    service.handle(
      daemon,
      path,
      req,
      request.new() |> request.set_body(coerce(Nil)),
    )
  assert response.status == 200
  let assert mist.Bytes(tree) = response.body
  let assert Ok(body) = bit_array.to_string(bytes_tree.to_bit_array(tree))
  body
}

/// A catalog that lists nothing and knows only that `seeing` reads images.
fn catalog() -> extension.Extension {
  extension.Extension(
    "fixture-catalog",
    "modalities for one model",
    [],
    [
      extension.ModelsPlugin(extension.ModelCatalog(
        fn(id, _) {
          case id == seeing {
            True ->
              Some(
                extension.ModelInfo(
                  ..extension.blank_model(id, "openai"),
                  input_modalities: ["text", "image"],
                ),
              )
            False -> None
          }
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

/// A daemon whose model facts come from `host`, as the server builds them.
fn daemon(home: String, host: runtime.Runtime) -> extension.Daemon {
  extension.Daemon(
    home,
    inbox.extension_inbox(),
    fn(_, _, _) { Error("no upstream") },
    fn(provider, endpoint) { runtime.model_names(host, provider, endpoint) },
    fn(snapshot) { runtime.profile_efforts_reader(host, home, snapshot) },
    fn(snapshot) { runtime.profile_model_info_reader(host, home, snapshot) },
    fn() { [] },
    fn() { Ok([]) },
    fn(_, _, _) { Nil },
    fn(_, _) { Nil },
    fn(_) { None },
    fn(session) {
      command.Context(
        fn(_) { panic as "no session state is read" },
        session,
        fn() { Error(Nil) },
      )
    },
    fn(_) { Ok(session_control.RunningState(True)) },
    fn() { Error(Nil) },
    jobs.capability(home),
    locations.capability(),
    worktree.origins(),
    fn(_) { dict.new() },
    extension.unscoped(runtime.ledger(host)),
  )
}

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b
