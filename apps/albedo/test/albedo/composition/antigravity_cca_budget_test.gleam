import albedo/runtime
import albedo_ext_antigravity/counter
import albedo_ext_antigravity/extension as antigravity
import albedo_ext_antigravity/generated/sql/counter_sql
import albedo_model as types
import albedo_openai
import albedo_sdk/extension
import albedo_sdk/key_environment
import albedo_sdk/storage
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/option.{None, Some}
import gleam/string

const gemini = "gemini-3-flash"

const claude = "claude-opus-5-5"

fn upstream(
  home: String,
  scope: storage.Storage,
  sent: process.Subject(albedo_openai.Exchange),
  model: String,
  answer: Result(types.Turn, types.Error),
) -> extension.Upstream {
  let context =
    extension.ModelContext(
      home,
      "cca-budget-session",
      "",
      "antigravity",
      model,
      types.ChatCompletions,
      Some(types.Low),
      False,
      None,
      key_environment.empty(),
      scope,
    )
  let assert Some(Ok(found)) =
    antigravity.resolve_with(context, fn(exchange, _, _) {
      process.send(sent, exchange)
      answer
    })
  found
}

pub fn claude_on_cca_bounds_clip_budget_and_30mb_payloads_test() -> Nil {
  use home, host, scope <- with_fixture
  let sent = process.new_subject()
  let claude_upstream =
    upstream(home, scope, sent, claude, Error(types.UnexpectedEnd))
  let gemini_upstream =
    upstream(
      home,
      scope,
      sent,
      gemini,
      Ok(types.Turn(None, [], [], None, types.Complete, None, [])),
    )
  assert claude_upstream.images.clip_budget < 30_000_000
  assert gemini_upstream.images.clip_budget == 67_108_864
  // Over 30 MB on Claude is refused locally as ContextTooLong with 0 sends.
  let oversized =
    types.Request(
      claude,
      None,
      [types.User(string.repeat("a", 30_100_000))],
      [],
      None,
      types.defaults,
    )
  let assert Error(types.Refused(types.ContextTooLong, None, _)) =
    claude_upstream.stream(oversized, fn(_) { types.Continue })
  assert process.receive(sent, 0) == Error(Nil)
  // Gemini keeps its 100 MB route and sends the same oversized payload.
  let assert Ok(_) =
    gemini_upstream.stream(types.Request(..oversized, model: gemini), fn(_) {
      types.Continue
    })
  let assert Ok(_) = process.receive(sent, 0)
  let _ = host
  Nil
}

fn with_fixture(
  run: fn(String, runtime.Runtime, storage.Storage) -> Nil,
) -> Nil {
  let home =
    "/tmp/albedo-cca-budget-"
    <> int.to_string(int.absolute_value(unique_integer()))
  let _ = make_dir(home)
  let _ =
    write_file(
      home <> "/creds.json",
      "{\"accounts\":{\"google-antigravity\":[{\"type\":\"oauth\",\"access\":\"tok\",\"refresh\":\"ref\",\"expires\":9999999999999,\"projectId\":\"proj\",\"email\":\"fixture@example.invalid\",\"extension_metadata\":{\"keep\":true}}]}}",
    )
  let _ =
    write_file(
      home <> "/antigravity.json",
      json.to_string(
        json.object([
          #("version", json.string("2.32.1")),
          #(
            "models",
            json.array([gemini, claude <> "-low"], fn(name) {
              json.object([
                #("id", json.string(name)),
                #("name", json.string(name)),
                #("context", json.int(200_000)),
                #("output", json.int(8192)),
                #("images", json.bool(True)),
              ])
            }),
          ),
          #("renamed", json.object([])),
        ]),
      ),
    )
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [])
  let scope = storage.new(runtime.ledger(host), "antigravity", counter.tables)
  let assert Ok(_) = storage.query(scope, counter_sql.initialise_schema)
  run(home, host, scope)
  runtime.stop(host)
  let _ = del_dir_r(home)
  Nil
}

@external(erlang, "erlang", "unique_integer")
fn unique_integer() -> Int

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file(path: String, text: String) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic
