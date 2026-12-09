//// MCP catalogue policy and the versioned external-term cache. The
//// connection lifecycle owns clients; operations remain typed inside the
//// runtime.

import albedo_bytes/digest
import albedo_bytes/scalars
import albedo_bytes/term_codec
import albedo_env/log
import albedo_ext_mcp/client
import albedo_ext_mcp/param_headers
import albedo_model as types
import albedo_protect
import gleam/bit_array
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type Kind {
  Tool
  Resource
  Prompt
}

pub type Operation {
  Operation(
    advertised: String,
    server: String,
    kind: Kind,
    raw: String,
    timeout: Int,
    description: String,
    schema: Dynamic,
    headers: List(param_headers.Header),
  )
}

pub type SummaryItem {
  SummaryItem(identifier: String, description: String)
}

pub type Summary {
  Summary(
    description: String,
    resources: List(SummaryItem),
    resource_templates: List(SummaryItem),
    prompts: List(SummaryItem),
  )
}

/// Required lists fail discovery. Templates and prompts remain optional, even
/// when their capability was advertised and listing them fails.
fn discover(
  name: String,
  connection: client.Client,
  timeout: Int,
  config: Dynamic,
) -> Result(#(List(Operation), Summary), Nil) {
  let capabilities = client.capabilities(connection)
  use tools <- result.try(required_list(
    connection,
    capabilities,
    "tools",
    "tools/list",
    "tools",
    timeout,
  ))
  use operations <- result.try(tool_operations(name, tools, timeout, config))
  use resources <- result.try(required_list(
    connection,
    capabilities,
    "resources",
    "resources/list",
    "resources",
    timeout,
  ))
  let templates = case has(capabilities, "resources") {
    True ->
      optional_list(
        connection,
        "resources/templates/list",
        "resourceTemplates",
        timeout,
      )
    False -> []
  }
  let prompts = case has(capabilities, "prompts") {
    True -> optional_list(connection, "prompts/list", "prompts", timeout)
    False -> []
  }
  let operations = case has(capabilities, "resources") {
    True -> list.append(operations, [resource_operation(name, timeout)])
    False -> operations
  }
  let operations = case prompts {
    [] -> operations
    _ -> list.append(operations, [prompt_operation(name, timeout)])
  }
  use resources <- result.try(summaries(resources, "uri"))
  use templates <- result.try(summaries(templates, "uriTemplate"))
  use prompts <- result.try(summaries(prompts, "name"))
  Ok(#(
    operations,
    Summary(
      describe(client.description(connection)),
      resources,
      templates,
      prompts,
    ),
  ))
}

fn required_list(
  connection: client.Client,
  capabilities: Dynamic,
  capability: String,
  method: String,
  key: String,
  timeout: Int,
) -> Result(List(Dynamic), Nil) {
  use <- bool.guard(when: !has(capabilities, capability), return: Ok([]))
  client.list(connection, method, key, timeout) |> result.replace_error(Nil)
}

fn optional_list(
  connection: client.Client,
  method: String,
  key: String,
  timeout: Int,
) -> List(Dynamic) {
  client.list(connection, method, key, timeout) |> result.unwrap([])
}

fn has(value: Dynamic, key: String) -> Bool {
  decode.run(value, decode.at([key], decode.dynamic)) |> result.is_ok
}

fn field(value: Dynamic, key: String, default: Dynamic) -> Dynamic {
  decode.run(value, decode.at([key], decode.dynamic)) |> result.unwrap(default)
}

fn object(fields: List(#(String, Dynamic))) -> Dynamic {
  fields
  |> list.map(fn(entry) { #(dynamic.string(entry.0), entry.1) })
  |> dynamic.properties
}

fn empty_object() -> Dynamic {
  object([])
}

fn is_object(value: Dynamic) -> Bool {
  decode.run(value, decode.dict(decode.string, decode.dynamic)) |> result.is_ok
}

fn text(value: Dynamic) -> String {
  decode.run(value, decode.string) |> result.unwrap("")
}

fn allowed(name: Dynamic, config: Dynamic) -> Bool {
  let disabled = field(config, "disabledTools", dynamic.list([]))
  let disabled =
    decode.run(disabled, decode.list(decode.dynamic)) |> result.unwrap([])
  let enabled = field(config, "enabledTools", dynamic.nil())
  let enabled =
    decode.run(enabled, decode.optional(decode.list(decode.dynamic)))
  let selected = case enabled {
    Ok(None) -> True
    Ok(Some(names)) -> list.contains(names, name)
    Error(_) -> False
  }
  selected && !list.contains(disabled, name)
}

/// The operations a server's listed `tools` become under `config`: the
/// selected ones in server order, at most 256, with an HTTP server's tools
/// whose `x-mcp-header` annotations are invalid left out. Error when a tool
/// is not an object or more than 256 are selected. Public so its policy can
/// be checked without a connection.
pub fn tool_operations(
  name: String,
  tools: List(Dynamic),
  timeout: Int,
  config: Dynamic,
) -> Result(List(Operation), Nil) {
  let http =
    list.contains(
      ["http", "editor_http"],
      text(field(config, "type", dynamic.nil())),
    )
  use operations <- result.try(
    list.try_fold(tools, [], fn(operations, tool) {
      add_tool_operation(operations, name, tool, timeout, config, http)
    }),
  )
  case list.length(operations) <= 256 {
    True -> Ok(list.reverse(operations))
    False -> Error(Nil)
  }
}

fn add_tool_operation(
  operations: List(Operation),
  name: String,
  tool: Dynamic,
  timeout: Int,
  config: Dynamic,
  http: Bool,
) -> Result(List(Operation), Nil) {
  use <- bool.guard(when: !is_object(tool), return: Error(Nil))
  let raw = field(tool, "name", dynamic.string(""))
  use <- bool.guard(when: !allowed(raw, config), return: Ok(operations))
  let schema = field(tool, "inputSchema", empty_object())
  let headers = param_headers.parse(schema)
  case http, headers {
    True, Error(Nil) -> {
      invalid_annotation(name, text(raw))
      Ok(operations)
    }
    _, _ -> {
      use raw <- result.try(
        decode.run(tool, decode.at(["name"], decode.string))
        |> result.replace_error(Nil),
      )
      let description =
        "Untrusted remote MCP tool '"
        <> raw
        <> "' from server '"
        <> name
        <> "'. "
        <> scalars.take_bytes(
          field(tool, "description", dynamic.string("")) |> text,
          4096,
        )
      Ok([
        operation(
          name,
          Tool,
          raw,
          timeout,
          description,
          safe_schema(schema),
          result.unwrap(headers, []),
        ),
        ..operations
      ])
    }
  }
}

fn operation(
  server: String,
  kind: Kind,
  raw: String,
  timeout: Int,
  description: String,
  schema: Dynamic,
  headers: List(param_headers.Header),
) -> Operation {
  Operation(
    advertised(server, raw, kind),
    server,
    kind,
    raw,
    timeout,
    description,
    schema,
    headers,
  )
}

pub fn kind_name(kind: Kind) -> String {
  case kind {
    Tool -> "tool"
    Resource -> "resource"
    Prompt -> "prompt"
  }
}

pub fn advertised(server: String, raw: String, kind: Kind) -> String {
  let kind = kind_name(kind)
  let hash =
    digest.sha256(<<server:utf8, 0, kind:utf8, 0, raw:utf8>>)
    |> digest.hex
    |> scalars.take_bytes(10)
  let prefix =
    scalars.take_bytes("mcp_" <> fragment(server) <> "_" <> fragment(raw), 52)
  prefix <> "_" <> hash
}

fn fragment(value: String) -> String {
  let fragment =
    fragment_bytes(<<value:utf8>>, [])
    |> trim_underscores
    |> list.reverse
    |> trim_underscores
    |> string.concat
  case fragment {
    "" -> "x"
    _ -> fragment
  }
}

fn trim_underscores(parts: List(String)) -> List(String) {
  case parts {
    ["_", ..rest] -> trim_underscores(rest)
    _ -> parts
  }
}

fn fragment_bytes(bytes: BitArray, output: List(String)) -> List(String) {
  case bytes {
    <<byte, rest:bytes>> -> {
      let byte = case byte >= 65 && byte <= 90 {
        True -> byte + 32
        False -> byte
      }
      let character = case
        byte >= 97 && byte <= 122 || byte >= 48 && byte <= 57
      {
        True -> bit_array.to_string(<<byte>>) |> result.unwrap("_")
        False -> "_"
      }
      fragment_bytes(rest, [character, ..output])
    }
    _ -> output
  }
}

fn safe_schema(schema: Dynamic) -> Dynamic {
  use <- bool.guard(
    when: is_object(schema) && encoded_size(schema) <= 262_144,
    return: schema,
  )
  object([#("type", dynamic.string("object"))])
}

fn resource_operation(server: String, timeout: Int) -> Operation {
  operation(
    server,
    Resource,
    "read_resource",
    timeout,
    "Read one MCP resource from server '" <> server <> "' by exact URI.",
    arguments_schema(["uri"], [#("uri", "string")]),
    [],
  )
}

fn prompt_operation(server: String, timeout: Int) -> Operation {
  operation(
    server,
    Prompt,
    "get_prompt",
    timeout,
    "Render one MCP prompt from server '" <> server <> "' by exact name.",
    arguments_schema(["name"], [#("name", "string"), #("arguments", "object")]),
    [],
  )
}

fn arguments_schema(
  required: List(String),
  properties: List(#(String, String)),
) -> Dynamic {
  object([
    #("type", dynamic.string("object")),
    #("additionalProperties", dynamic.bool(False)),
    #("required", dynamic.list(list.map(required, dynamic.string))),
    #(
      "properties",
      object(
        list.map(properties, fn(property) {
          #(property.0, object([#("type", dynamic.string(property.1))]))
        }),
      ),
    ),
  ])
}

fn summaries(
  items: List(Dynamic),
  key: String,
) -> Result(List(SummaryItem), Nil) {
  list.try_map(items, fn(item) {
    case is_object(item) {
      False -> Error(Nil)
      True ->
        Ok(SummaryItem(
          scalars.take_bytes(text(field(item, key, dynamic.string(""))), 2048),
          scalars.take_bytes(
            text(field(item, "description", dynamic.string(""))),
            2048,
          ),
        ))
    }
  })
}

fn describe(description: String) -> String {
  let flat = flatten_whitespace(description) |> string.trim
  // nolint: albedo_text_scalars -- Preserve the existing catalogue grapheme limit.
  case string.length(flat) > 240 {
    // nolint: albedo_text_scalars -- Preserve the existing catalogue grapheme limit.
    True -> string.slice(flat, 0, 239) <> "…"
    False -> flat
  }
}

pub fn catalogue_context(
  label: String,
  catalogues: List(#(String, List(Operation), Summary)),
) -> List(String) {
  case catalogues {
    [] -> []
    _ -> [label <> ", one JSON line each:", ..list.map(catalogues, server_line)]
  }
}

fn summary_json(items: List(SummaryItem), key: String) -> Dynamic {
  dynamic.list(
    list.map(items, fn(item) {
      object([
        #(key, dynamic.string(item.identifier)),
        #("description", dynamic.string(item.description)),
      ])
    }),
  )
}

fn server_line(catalogue: #(String, List(Operation), Summary)) -> String {
  let #(name, operations, summary) = catalogue
  let fields = [
    #("server", dynamic.string(name)),
    #(
      "operations",
      dynamic.list(
        list.map(operations, fn(operation) { dynamic.string(operation.raw) }),
      ),
    ),
  ]
  let fields = case summary.description {
    "" -> fields
    _ ->
      list.append(fields, [
        #("description", dynamic.string(summary.description)),
      ])
  }
  let fields =
    list.fold(
      [
        #("resources", "uri", summary.resources),
        #("resourceTemplates", "uriTemplate", summary.resource_templates),
        #("prompts", "name", summary.prompts),
      ],
      fields,
      fn(fields, entry) {
        case entry.2 {
          [] -> fields
          _ -> list.append(fields, [#(entry.0, summary_json(entry.2, entry.1))])
        }
      },
    )
  encode_json(object(fields))
}

pub fn definitions(operations: List(Operation)) -> String {
  operations
  |> list.map(fn(operation) {
    object([
      #("name", dynamic.string(operation.advertised)),
      #("server", dynamic.string(operation.server)),
      #("kind", dynamic.string(kind_name(operation.kind))),
      #("tool", dynamic.string(operation.raw)),
      #("description", dynamic.string(operation.description)),
      #("parameters", operation.schema),
    ])
  })
  |> dynamic.list
  |> encode_json
}

pub fn find(
  operations: List(Operation),
  name: String,
) -> Result(Operation, Nil) {
  list.find(operations, fn(operation) { operation.advertised == name })
}

pub fn valid(operations: List(Operation)) -> Bool {
  let names = list.map(operations, fn(operation) { operation.advertised })
  list.length(operations) <= 512
  && list.length(list.unique(names)) == list.length(names)
}

fn encoded_size(value: Dynamic) -> Int {
  encode_json(value) |> string.code_unit_size
}

fn encode_json(value: Dynamic) -> String {
  types.encode_value(value) |> json.to_string
}

/// Each run of ASCII whitespace as one space.
fn flatten_whitespace(value: String) -> String {
  case string.utf_codepoint(32) {
    Error(Nil) -> value
    Ok(space) ->
      value
      |> string.to_utf_codepoints
      |> list.fold(#([], False), fn(state, codepoint) {
        let #(output, spaced) = state
        case string.utf_codepoint_to_int(codepoint) {
          9 | 10 | 11 | 12 | 13 | 32 if spaced -> state
          9 | 10 | 11 | 12 | 13 | 32 -> #([space, ..output], True)
          _ -> #([codepoint, ..output], False)
        }
      })
      |> fn(state) { list.reverse(state.0) }
      |> string.from_utf_codepoints
  }
}

fn invalid_annotation(server: String, tool: String) -> Nil {
  log.warning(
    "MCP server "
    <> server
    <> ": tool "
    <> tool
    <> " has an invalid x-mcp-header and is left out",
  )
}

/// Discovery for the connection lifecycle (`endpoint.discover`). A crash on
/// a malformed server value fails discovery.
pub fn discover_guarded(
  name: String,
  connection: client.Client,
  timeout: Int,
  config: Dynamic,
) -> Result(#(List(Operation), Summary), Nil) {
  albedo_protect.attempt(fn() { discover(name, connection, timeout, config) })
  |> result.replace_error(Nil)
  |> result.flatten
}

// Saved catalogues use the version 2 external-term cache: atom-keyed maps,
// not Gleam records, so old and new daemons read the same rows.

/// A catalogue as saved in `mcp_catalogues`.
pub fn encode(catalogue: #(List(Operation), Summary)) -> BitArray {
  let #(operations, summary) = catalogue
  term_codec.encode(#(
    2,
    list.map(operations, saved_operation),
    saved_summary(summary),
  ))
}

/// The catalogue a saved row holds, or None when it is not one this daemon
/// can read.
pub fn saved(value: Option(BitArray)) -> Option(#(List(Operation), Summary)) {
  case value {
    None -> None
    Some(encoded) -> {
      // Safe decoding refuses atoms this node has not created. Create the
      // cache's atoms here rather than rely on the compiler keeping them as
      // this module's literals. Any other atom still rejects the row.
      let _created = cache_atoms()
      case term_codec.decode_safe(encoded) {
        Error(Nil) -> None
        Ok(term) -> decode.run(term, saved_decoder()) |> option.from_result
      }
    }
  }
}

/// Every atom a version 2 cache holds: the map keys and operation kinds.
/// `saved` calls this before safe decode, and tests hold the encoder to it.
pub fn cache_atoms() -> List(atom.Atom) {
  [
    atom.create("advertised"),
    atom.create("server"),
    atom.create("kind"),
    atom.create("raw"),
    atom.create("timeout"),
    atom.create("description"),
    atom.create("schema"),
    atom.create("headers"),
    atom.create("resources"),
    atom.create("resource_templates"),
    atom.create("prompts"),
    atom.create("tool"),
    atom.create("resource"),
    atom.create("prompt"),
  ]
}

fn kind_atom(kind: Kind) -> atom.Atom {
  case kind {
    Tool -> atom.create("tool")
    Resource -> atom.create("resource")
    Prompt -> atom.create("prompt")
  }
}

fn saved_operation(operation: Operation) -> Dynamic {
  let fields = [
    #(
      atom.to_dynamic(atom.create("advertised")),
      dynamic.string(operation.advertised),
    ),
    #(atom.to_dynamic(atom.create("server")), dynamic.string(operation.server)),
    #(
      atom.to_dynamic(atom.create("kind")),
      atom.to_dynamic(kind_atom(operation.kind)),
    ),
    #(atom.to_dynamic(atom.create("raw")), dynamic.string(operation.raw)),
    #(atom.to_dynamic(atom.create("timeout")), dynamic.int(operation.timeout)),
    #(
      atom.to_dynamic(atom.create("description")),
      dynamic.string(operation.description),
    ),
    #(atom.to_dynamic(atom.create("schema")), operation.schema),
  ]
  case operation.headers {
    [] -> dynamic.properties(fields)
    headers ->
      dynamic.properties([
        #(
          atom.to_dynamic(atom.create("headers")),
          dynamic.list(
            list.map(headers, fn(header) {
              dynamic.array([
                dynamic.list(list.map(header.0, dynamic.string)),
                dynamic.string(header.1),
              ])
            }),
          ),
        ),
        ..fields
      ])
  }
}

fn saved_summary(summary: Summary) -> Dynamic {
  dynamic.properties([
    #(
      atom.to_dynamic(atom.create("description")),
      dynamic.string(summary.description),
    ),
    #(
      atom.to_dynamic(atom.create("resources")),
      saved_items(summary.resources, "uri"),
    ),
    #(
      atom.to_dynamic(atom.create("resource_templates")),
      saved_items(summary.resource_templates, "uriTemplate"),
    ),
    #(
      atom.to_dynamic(atom.create("prompts")),
      saved_items(summary.prompts, "name"),
    ),
  ])
}

fn saved_items(items: List(SummaryItem), name: String) -> Dynamic {
  dynamic.list(
    list.map(items, fn(item) {
      object([
        #(name, dynamic.string(item.identifier)),
        #("description", dynamic.string(item.description)),
      ])
    }),
  )
}

fn saved_decoder() -> decode.Decoder(#(List(Operation), Summary)) {
  use <- tuple(3)
  use version <- decode.field(0, decode.int)
  use operations <- decode.field(1, decode.list(saved_operation_decoder()))
  use summary <- decode.field(2, saved_summary_decoder())
  case version {
    2 -> decode.success(#(operations, summary))
    _ -> decode.failure(#(operations, summary), "version 2 catalogue")
  }
}

/// `next` for an Erlang tuple of exactly `size` elements.
fn tuple(size: Int, next: fn() -> decode.Decoder(a)) -> decode.Decoder(a) {
  use value <- decode.then(decode.dynamic)
  let sized =
    dynamic.classify(value) == "Array"
    && result.is_ok(decode.run(value, decode.at([size - 1], decode.dynamic)))
    && result.is_error(decode.run(value, decode.at([size], decode.dynamic)))
  case sized {
    True -> next()
    False -> decode.then(decode.failure(Nil, "tuple"), fn(_) { next() })
  }
}

fn saved_operation_decoder() -> decode.Decoder(Operation) {
  use advertised <- decode.field(
    atom.to_dynamic(atom.create("advertised")),
    decode.string,
  )
  use server <- decode.field(
    atom.to_dynamic(atom.create("server")),
    decode.string,
  )
  use kind <- decode.field(atom.to_dynamic(atom.create("kind")), kind_decoder())
  use raw <- decode.field(atom.to_dynamic(atom.create("raw")), decode.string)
  use timeout <- decode.field(
    atom.to_dynamic(atom.create("timeout")),
    decode.int,
  )
  use description <- decode.field(
    atom.to_dynamic(atom.create("description")),
    decode.string,
  )
  use schema <- decode.field(
    atom.to_dynamic(atom.create("schema")),
    decode.dynamic,
  )
  use headers <- decode.optional_field(
    atom.to_dynamic(atom.create("headers")),
    [],
    decode.list({
      use <- tuple(2)
      use path <- decode.field(0, decode.list(decode.string))
      use name <- decode.field(1, decode.string)
      decode.success(#(path, name))
    }),
  )
  case is_object(schema) {
    True ->
      decode.success(Operation(
        advertised,
        server,
        kind,
        raw,
        timeout,
        description,
        schema,
        headers,
      ))
    False ->
      decode.failure(
        Operation(
          advertised,
          server,
          kind,
          raw,
          timeout,
          description,
          schema,
          headers,
        ),
        "object schema",
      )
  }
}

fn kind_decoder() -> decode.Decoder(Kind) {
  use kind <- decode.then(atom.decoder())
  case atom.to_string(kind) {
    "tool" -> decode.success(Tool)
    "resource" -> decode.success(Resource)
    "prompt" -> decode.success(Prompt)
    _ -> decode.failure(Tool, "operation kind")
  }
}

fn saved_summary_decoder() -> decode.Decoder(Summary) {
  use _ <- decode.then(decode.dict(decode.dynamic, decode.dynamic))
  use description <- decode.optional_field(
    atom.to_dynamic(atom.create("description")),
    "",
    decode.string,
  )
  use resources <- decode.optional_field(
    atom.to_dynamic(atom.create("resources")),
    [],
    decode.list(saved_item_decoder("uri")),
  )
  use templates <- decode.optional_field(
    atom.to_dynamic(atom.create("resource_templates")),
    [],
    decode.list(saved_item_decoder("uriTemplate")),
  )
  use prompts <- decode.optional_field(
    atom.to_dynamic(atom.create("prompts")),
    [],
    decode.list(saved_item_decoder("name")),
  )
  decode.success(Summary(description, resources, templates, prompts))
}

fn saved_item_decoder(name: String) -> decode.Decoder(SummaryItem) {
  use _ <- decode.then(decode.dict(decode.dynamic, decode.dynamic))
  use identifier <- decode.optional_field(name, "", decode.string)
  use description <- decode.optional_field("description", "", decode.string)
  decode.success(SummaryItem(identifier, description))
}
