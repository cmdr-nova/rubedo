//// Catalogue policy (extensions/mcp/README.md, "Catalogue policy and cache"): a
//// server's selected tools keep server order, at most 256 of them; an HTTP
//// server's tool with an invalid `x-mcp-header` is left out while a stdio
//// server keeps it without headers; descriptions are bounded; the joined
//// catalogue holds at most 512 operations with distinct advertised
//// identifiers; and a saved catalogue reads back as it was written.
////
//// Defects: a selection that reorders or drops tools, ignores the enabled
//// or disabled lists, lets the 257th tool through, keeps an invalid
//// annotation over HTTP, leaves a description unbounded or cut inside a
//// character, accepts duplicate identifiers or a 513th operation, or a
//// cache that does not round-trip a schema (draft-07 `id` included). The
//// generator draws one to four servers with tool counts around the caps,
//// names from a small pool with repeats and unicode, and schemas of each
//// kind; the oracle is the rule list written out above.

import albedo_bytes
import albedo_ext_mcp/catalogue
import albedo_property
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import qcheck.{type Generator}

type Schema {
  Plain
  Draft07
  Mirrored
  Broken
}

type Tool {
  Tool(name: String, description: String, schema: Schema)
}

type Server {
  Server(
    name: String,
    http: Bool,
    tools: List(Tool),
    enabled: option.Option(List(String)),
    disabled: List(String),
  )
}

const names = ["echo", "shout", "é", "read/file", "echo", "x y"]

fn pick(values: List(a)) -> Generator(a) {
  let assert [first, ..] = values
  qcheck.from_generators(qcheck.return(first), list.map(values, qcheck.return))
}

fn tool() -> Generator(Tool) {
  use name <- qcheck.bind(
    qcheck.from_weighted_generators(#(3, pick(names)), [
      #(
        1,
        qcheck.map(qcheck.bounded_int(0, 400), fn(n) {
          "tool" <> string.inspect(n)
        }),
      ),
    ]),
  )
  use long <- qcheck.bind(qcheck.bool())
  use offset <- qcheck.bind(qcheck.bounded_int(0, 3))
  use scalar <- qcheck.bind(pick(["é", "€", "😀"]))
  use schema <- qcheck.map(
    pick([Plain, Draft07, Mirrored, Broken, Plain, Plain]),
  )
  let description = case long {
    True -> string.repeat("a", 4092 + offset) <> scalar <> scalar <> "\n\ttail"
    False -> "a tool"
  }
  Tool(name, description, schema)
}

fn server(name: String) -> Generator(Server) {
  use http <- qcheck.bind(qcheck.bool())
  use count <- qcheck.bind(
    qcheck.from_weighted_generators(#(4, qcheck.bounded_int(0, 6)), [
      #(1, qcheck.bounded_int(254, 258)),
    ]),
  )
  use tools <- qcheck.bind(qcheck.fixed_length_list_from(tool(), count))
  use enabled <- qcheck.bind(
    qcheck.from_weighted_generators(#(3, qcheck.return(None)), [
      #(
        1,
        qcheck.map(
          qcheck.generic_list(pick(names), qcheck.bounded_int(0, 3)),
          Some,
        ),
      ),
    ]),
  )
  use disabled <- qcheck.map(qcheck.generic_list(
    pick(names),
    qcheck.bounded_int(0, 2),
  ))
  Server(name, http, tools, enabled, disabled)
}

fn servers() -> Generator(List(Server)) {
  use count <- qcheck.bind(qcheck.bounded_int(1, 4))
  let all = ["alpha", "Beta", "alpha", "☃"] |> list.take(count)
  list.fold(all, qcheck.return([]), fn(acc, name) {
    use done <- qcheck.bind(acc)
    use next <- qcheck.map(server(name))
    list.append(done, [next])
  })
}

fn schema_json(schema: Schema) -> json.Json {
  let message = fn(extra) {
    json.object([
      #("type", json.string("object")),
      #(
        "properties",
        json.object([
          #("message", json.object([#("type", json.string("string")), ..extra])),
        ]),
      ),
    ])
  }
  case schema {
    Plain -> message([])
    Draft07 ->
      json.object([
        #("$schema", json.string("http://json-schema.org/draft-07/schema#")),
        #("type", json.string("object")),
        #(
          "properties",
          json.object([#("id", json.object([#("type", json.string("string"))]))]),
        ),
      ])
    Mirrored -> message([#("x-mcp-header", json.string("Message"))])
    Broken ->
      json.object([
        #("type", json.string("object")),
        #(
          "properties",
          json.object([
            #(
              "list",
              json.object([
                #("type", json.string("array")),
                #("items", json.object([#("x-mcp-header", json.string("X"))])),
              ]),
            ),
          ]),
        ),
      ])
  }
}

fn dynamic_of(value: json.Json) -> Dynamic {
  let assert Ok(found) = json.parse(json.to_string(value), decode.dynamic)
  found
}

fn listed(server: Server) -> List(Dynamic) {
  list.map(server.tools, fn(tool) {
    dynamic_of(
      json.object([
        #("name", json.string(tool.name)),
        #("description", json.string(tool.description)),
        #("inputSchema", schema_json(tool.schema)),
      ]),
    )
  })
}

fn config(server: Server) -> Dynamic {
  dynamic_of(
    json.object([
      #(
        "type",
        json.string(case server.http {
          True -> "http"
          False -> "stdio"
        }),
      ),
      #(
        "enabledTools",
        json.nullable(server.enabled, json.array(_, json.string)),
      ),
      #("disabledTools", json.array(server.disabled, json.string)),
    ]),
  )
}

/// The tools the rules select, in order.
fn expected(server: Server) -> List(Tool) {
  list.filter(server.tools, fn(tool) {
    let enabled = case server.enabled {
      None -> True
      Some(names) -> list.contains(names, tool.name)
    }
    enabled
    && !list.contains(server.disabled, tool.name)
    && !{ server.http && tool.schema == Broken }
  })
}

pub fn a_catalogue_follows_its_policy_test() -> Nil {
  use servers <- albedo_property.run(120, servers())
  let joined =
    list.flat_map(servers, fn(server) {
      let found =
        catalogue.tool_operations(
          server.name,
          listed(server),
          5000,
          config(server),
        )
      let want = expected(server)
      case list.length(want) > 256 {
        True -> {
          assert found == Error(Nil)
          []
        }
        False -> {
          let assert Ok(operations) = found
          assert list.map(operations, fn(op) { op.raw })
            == list.map(want, fn(tool) { tool.name })
          list.each(list.zip(operations, want), fn(pair) {
            let #(op, tool) = pair
            assert op.advertised
              == catalogue.advertised(server.name, tool.name, catalogue.Tool)
            assert op.kind == catalogue.Tool
            // The fixed preamble, then the longest valid UTF-8 prefix of at
            // most 4096 bytes of the server's own words.
            let preamble =
              "Untrusted remote MCP tool '"
              <> tool.name
              <> "' from server '"
              <> server.name
              <> "'. "
            assert string.starts_with(op.description, preamble)
            let assert Ok(kept) = after_prefix(op.description, preamble)
            assert is_max_utf8_prefix(tool.description, kept, 4096)
            case tool.schema {
              Mirrored if server.http -> {
                assert op.headers != []
              }
              Broken -> {
                assert op.headers == []
              }
              _ -> Nil
            }
            assert op.schema == dynamic_of(schema_json(tool.schema))
          })
          operations
        }
      }
    })
  let advertised = list.map(joined, fn(op) { op.advertised })
  assert catalogue.valid(joined)
    == {
      list.length(joined) <= 512
      && list.length(list.unique(advertised)) == list.length(advertised)
    }
  let summary = catalogue.Summary("", [], [], [])
  assert catalogue.saved(Some(catalogue.encode(#(joined, summary))))
    == Some(#(joined, summary))
  Nil
}

fn after_prefix(text: String, prefix: String) -> Result(String, Nil) {
  let size = string.code_unit_size(prefix)
  let prefix_bytes = <<prefix:utf8>>
  case <<text:utf8>> {
    <<head:bytes-size(size), rest:bytes>> if head == prefix_bytes ->
      albedo_bytes.utf8(rest)
    _ -> Error(Nil)
  }
}

fn is_max_utf8_prefix(full: String, kept: String, limit: Int) -> Bool {
  let kept_size = string.code_unit_size(kept)
  let kept_bytes = <<kept:utf8>>
  let valid_utf8 = albedo_bytes.utf8(kept_bytes) == Ok(kept)
  case <<full:utf8>> {
    <<head:bytes-size(kept_size), rest:bytes>>
      if valid_utf8 && kept_size <= limit && head == kept_bytes
    ->
      case rest {
        <<>> -> True
        <<next:utf8_codepoint, _:bytes>> ->
          kept_size + bit_array.byte_size(<<next:utf8_codepoint>>) > limit
        _ -> False
      }
    _ -> False
  }
}
