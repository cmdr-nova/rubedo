//// MCP catalogue policy. Native code owns connections and the versioned
//// external-term cache; operations remain typed between those boundaries.

import albedo/harness/extensions/mcp/client
import albedo/harness/extensions/mcp/param_headers
import albedo/harness/sdk/digest
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/list
import gleam/option.{None, Some}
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
pub fn discover(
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
  case has(capabilities, capability) {
    True ->
      client.list(connection, method, key, timeout) |> result.replace_error(Nil)
    False -> Ok([])
  }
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

fn tool_operations(
  name: String,
  tools: List(Dynamic),
  timeout: Int,
  config: Dynamic,
) -> Result(List(Operation), Nil) {
  let http = text(field(config, "type", dynamic.nil())) == "http"
  use operations <- result.try(
    list.try_fold(tools, [], fn(operations, tool) {
      use _ <- result.try(case is_object(tool) {
        True -> Ok(Nil)
        False -> Error(Nil)
      })
      let raw = field(tool, "name", dynamic.string(""))
      case allowed(raw, config) {
        False -> Ok(operations)
        True -> {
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
                <> bounded(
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
      }
    }),
  )
  case list.length(operations) <= 256 {
    True -> Ok(list.reverse(operations))
    False -> Error(Nil)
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

fn kind_name(kind: Kind) -> String {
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
    |> bounded(10)
  let prefix = bounded("mcp_" <> fragment(server) <> "_" <> fragment(raw), 52)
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
  case is_object(schema) && encoded_size(schema) <= 262_144 {
    True -> schema
    False -> object([#("type", dynamic.string("object"))])
  }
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
          bounded(text(field(item, key, dynamic.string(""))), 2048),
          bounded(text(field(item, "description", dynamic.string(""))), 2048),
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

@external(erlang, "albedo_mcp_catalogue", "bounded")
fn bounded(value: String, limit: Int) -> String

@external(erlang, "albedo_mcp_catalogue", "encoded_size")
fn encoded_size(value: Dynamic) -> Int

@external(erlang, "albedo_mcp_catalogue", "encode_json")
fn encode_json(value: Dynamic) -> String

@external(erlang, "albedo_mcp_catalogue", "flatten_whitespace")
fn flatten_whitespace(value: String) -> String

@external(erlang, "albedo_mcp_catalogue", "invalid_annotation")
fn invalid_annotation(server: String, tool: String) -> Nil
