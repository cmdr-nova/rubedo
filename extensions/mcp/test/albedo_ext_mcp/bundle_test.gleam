//// In-memory tool definition compilation and name resolution in `bundle.gleam`.
//// Catalogue unit tests (`catalogue_test` and `catalogue_model_test`) cover
//// discovery, caps, and the v2 external-term cache, while E2E covers a live
//// session turn; neither exercises arbitrary in-memory `Bundle` definition
//// building, invalid schema rejection, or exact/bare/`server/tool`/ambiguous
//// lookup collisions directly.
////
//// Defects: definitions JSON diverging from `catalogue.definitions`, invalid or
//// unencodable schemas crashing instead of failing validation, bare raw tool
//// names resolving without `server/`, ambiguous `server/tool` or duplicate
//// advertised names returning a hit instead of `"unknown"`, or wrong RPC error
//// tuples/messages.

import albedo_ext_mcp/bundle
import albedo_ext_mcp/catalogue
import albedo_ext_mcp/endpoint
import albedo_ext_mcp/watcher
import albedo_property
import albedo_sdk/extension
import albedo_sdk/worker
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/string
import gleeunit/should
import qcheck.{type Generator}

const unknown_error = #(
  "unknown",
  "unknown MCP operation; mcp.tools() lists them",
)

const invalid_catalogue_error = #("mcp", "MCP catalogue is invalid")

const invalid_definitions_error =
  "MCP discovery returned invalid tool definitions"

fn object_schema(extra: List(#(String, json.Json))) -> Dynamic {
  let assert Ok(value) =
    json.object([#("type", json.string("object")), ..extra])
    |> json.to_string
    |> json.parse(decode.dynamic)
  value
}

fn make_op(
  advertised: String,
  server: String,
  kind: catalogue.Kind,
  raw: String,
  description: String,
  schema: Dynamic,
) -> catalogue.Operation {
  catalogue.Operation(
    advertised: advertised,
    server: server,
    kind: kind,
    raw: raw,
    timeout: 5000,
    description: description,
    schema: schema,
    headers: [],
  )
}

fn pick(values: List(a)) -> Generator(a) {
  let assert [first, ..] = values
  qcheck.from_generators(qcheck.return(first), list.map(values, qcheck.return))
}

fn gen_kind() -> Generator(catalogue.Kind) {
  pick([catalogue.Tool, catalogue.Resource, catalogue.Prompt])
}

fn gen_schema() -> Generator(Dynamic) {
  pick([
    object_schema([]),
    object_schema([
      #(
        "properties",
        json.object([
          #("message", json.object([#("type", json.string("string"))])),
        ]),
      ),
      #("required", json.array(["message"], json.string)),
    ]),
    object_schema([
      #("$schema", json.string("http://json-schema.org/draft-07/schema#")),
      #(
        "properties",
        json.object([#("id", json.object([#("type", json.string("string"))]))]),
      ),
    ]),
  ])
}

fn gen_operation() -> Generator(catalogue.Operation) {
  use server <- qcheck.bind(pick(["alpha", "beta", "s_1"]))
  use kind <- qcheck.bind(gen_kind())
  use raw <- qcheck.bind(
    pick(["echo", "shout", "read_resource", "get_prompt", "read/file"]),
  )
  use custom_adv <- qcheck.bind(
    pick([
      catalogue.advertised(server, raw, kind),
      catalogue.advertised(server, raw, kind),
      "bare_unique_" <> server,
      "dup_adv",
    ]),
  )
  use description <- qcheck.bind(
    pick(["Plain tool", "Line1\nLine2 \"quoted\" ☃", ""]),
  )
  use schema <- qcheck.map(gen_schema())
  make_op(custom_adv, server, kind, raw, description, schema)
}

fn decode_json_text(text: String) -> Dynamic {
  let assert Ok(parsed) = json.parse(text, decode.dynamic)
  parsed
}

pub fn compiled_definitions_match_catalogue_definitions_property_test() -> Nil {
  use operations <- albedo_property.run(
    120,
    qcheck.generic_list(gen_operation(), qcheck.bounded_int(0, 12)),
  )
  let compiled = bundle.compile_definitions(operations)
  assert bundle.validate_compiled_definitions(compiled) == Ok(Nil)
  let assert Ok(encoded) = bundle.compiled_definitions_json(compiled)
  assert decode_json_text(json.to_string(encoded))
    == decode_json_text(catalogue.definitions(operations))
  Nil
}

fn count_slashes(text: String) -> Int {
  string.to_graphemes(text)
  |> list.count(fn(char) { char == "/" })
}

fn oracle_resolve(
  operations: List(catalogue.Operation),
  query: String,
) -> Result(String, #(String, String)) {
  let slash_pair = case count_slashes(query) {
    1 -> string.split_once(query, "/")
    _ -> Error(Nil)
  }
  let matches =
    list.filter(operations, fn(op) {
      let exact = op.advertised == query
      let by_pair = case slash_pair {
        Ok(#(server, raw)) -> op.server == server && op.raw == raw
        Error(Nil) -> False
      }
      exact || by_pair
    })
  case matches {
    [single] -> Ok(single.advertised)
    _ -> Error(unknown_error)
  }
}

fn gen_operations_and_query() -> Generator(#(List(catalogue.Operation), String)) {
  use operations <- qcheck.bind(qcheck.generic_list(
    gen_operation(),
    qcheck.bounded_int(0, 8),
  ))
  let static_queries = [
    "echo",
    "shout",
    "read_resource",
    "dup_adv",
    "alpha/echo",
    "beta/echo",
    "alpha/read_resource",
    "alpha/read/file",
    "missing/echo",
    "alpha/missing",
    "",
  ]
  let dynamic_queries =
    list.flat_map(operations, fn(op) {
      [op.advertised, op.server <> "/" <> op.raw, op.raw]
    })
  use query <- qcheck.map(pick(list.append(static_queries, dynamic_queries)))
  #(operations, query)
}

pub fn in_memory_name_resolution_follows_contract_property_test() -> Nil {
  use pair <- albedo_property.run(200, gen_operations_and_query())
  let #(operations, query) = pair
  let compiled = bundle.compile_definitions(operations)
  assert bundle.resolve_definition_name(compiled, query)
    == oracle_resolve(operations, query)
  Nil
}

pub fn bundle_definitions_json_and_resolve_name_work_end_to_end_test() -> Nil {
  let alpha_echo =
    make_op(
      catalogue.advertised("alpha", "echo", catalogue.Tool),
      "alpha",
      catalogue.Tool,
      "echo",
      "Echo on alpha",
      object_schema([]),
    )
  let beta_echo =
    make_op(
      catalogue.advertised("beta", "echo", catalogue.Tool),
      "beta",
      catalogue.Tool,
      "echo",
      "Echo on beta",
      object_schema([]),
    )
  let alpha_tool_read =
    make_op(
      catalogue.advertised("alpha", "read_resource", catalogue.Tool),
      "alpha",
      catalogue.Tool,
      "read_resource",
      "Tool named read_resource",
      object_schema([]),
    )
  let alpha_res_read =
    make_op(
      catalogue.advertised("alpha", "read_resource", catalogue.Resource),
      "alpha",
      catalogue.Resource,
      "read_resource",
      "Resource reader",
      object_schema([]),
    )
  let bare_unique =
    make_op(
      "unique_bare",
      "gamma",
      catalogue.Prompt,
      "get_prompt",
      "Prompt renderer",
      object_schema([]),
    )
  let operations = [
    alpha_echo,
    beta_echo,
    alpha_tool_read,
    alpha_res_read,
    bare_unique,
  ]
  let assert Ok(b) =
    bundle.test_bundle(operations, extension.preparation_owner(process.self()))
  let closer = bundle.closer(b)
  let #(_, watching) = bundle.workers(closer)
  let monitor = process.monitor(worker.pid(watcher.handle(watching)))

  bundle.validate_definitions(b) |> should.equal(Ok(Nil))
  let assert Ok(encoded) = bundle.definitions_json(b)
  decode_json_text(json.to_string(encoded))
  |> should.equal(decode_json_text(catalogue.definitions(operations)))
  decode_json_text(bundle.definitions(b))
  |> should.equal(decode_json_text(catalogue.definitions(operations)))

  // Exact match on advertised name (including bare unique advertised name).
  bundle.resolve_name(b, alpha_echo.advertised)
  |> should.equal(Ok(alpha_echo.advertised))
  bundle.resolve_name(b, "unique_bare") |> should.equal(Ok("unique_bare"))
  bundle.resolve_name(b, alpha_tool_read.advertised)
  |> should.equal(Ok(alpha_tool_read.advertised))

  // Slash-qualified server/tool resolution when unique.
  bundle.resolve_name(b, "alpha/echo")
  |> should.equal(Ok(alpha_echo.advertised))
  bundle.resolve_name(b, "beta/echo")
  |> should.equal(Ok(beta_echo.advertised))

  // Bare raw tool names never resolve without server/ (when != advertised).
  bundle.resolve_name(b, "echo") |> should.equal(Error(unknown_error))

  // Ambiguous server/tool (tool + resource sharing raw name) refuses as unknown.
  bundle.resolve_name(b, "alpha/read_resource")
  |> should.equal(Error(unknown_error))

  // Unknown tools refuse with the exact error tuple.
  bundle.resolve_name(b, "missing/echo") |> should.equal(Error(unknown_error))
  bundle.resolve_name(b, "alpha/missing") |> should.equal(Error(unknown_error))
  bundle.resolve_name(b, "") |> should.equal(Error(unknown_error))

  bundle.close(closer)
  let assert Ok(process.ProcessDown(..)) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(endpoint.close_ms + 1000)
  Nil
}

pub fn ambiguous_bare_advertised_name_is_refused_test() -> Nil {
  let first =
    make_op(
      "dup_tool",
      "alpha",
      catalogue.Tool,
      "t1",
      "First",
      object_schema([]),
    )
  let second =
    make_op(
      "dup_tool",
      "beta",
      catalogue.Tool,
      "t2",
      "Second",
      object_schema([]),
    )
  let compiled = bundle.compile_definitions([first, second])
  bundle.resolve_definition_name(compiled, "dup_tool")
  |> should.equal(Error(unknown_error))
}

pub fn invalid_schema_fails_bundle_definition_validation_without_crashing_test() -> Nil {
  let non_object =
    make_op(
      "mcp_alpha_bad_1",
      "alpha",
      catalogue.Tool,
      "bad",
      "Non-object schema",
      dynamic.int(42),
    )
  let unencodable =
    make_op(
      "mcp_alpha_bad_2",
      "alpha",
      catalogue.Tool,
      "bad2",
      "Unencodable tuple inside schema",
      dynamic.properties([
        #(dynamic.string("bad"), dynamic.array([dynamic.int(1)])),
      ]),
    )
  list.each([non_object, unencodable], fn(op) {
    let assert Ok(b) =
      bundle.test_bundle([op], extension.preparation_owner(process.self()))
    let closer = bundle.closer(b)
    bundle.validate_definitions(b)
    |> should.equal(Error(invalid_definitions_error))
    bundle.definitions_json(b)
    |> should.equal(Error(invalid_catalogue_error))
    bundle.resolve_name(b, op.advertised) |> should.equal(Error(unknown_error))
    bundle.close(closer)
  })
}
