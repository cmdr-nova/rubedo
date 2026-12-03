//// Session-scoped Python RPC over one immutable skills catalog snapshot.

import albedo_sdk/rpc
import albedo_sdk/skills/catalog
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/result

/// `loaded` hears of each skill the model loads: a read of its `SKILL.md`
/// from the start. Other resources and later pages are not loads.
pub fn handle(
  snapshot: catalog.Catalog,
  loaded: fn(catalog.Load) -> Nil,
  method: String,
  args: dynamic.Dynamic,
) -> Result(json.Json, #(String, String)) {
  rpc.serve(
    method,
    args,
    fn(method, args) { dispatch(snapshot, loaded, method, args) },
    fn(message) { #("skills", message) },
  )
}

fn parse(
  args: dynamic.Dynamic,
  allowed: List(String),
  decoder: decode.Decoder(a),
) -> Result(a, String) {
  rpc.args(args, allowed, decoder, "invalid skills arguments")
}

fn dispatch(
  snapshot: catalog.Catalog,
  loaded: fn(catalog.Load) -> Nil,
  method: String,
  args: dynamic.Dynamic,
) -> Result(json.Json, String) {
  case method {
    "skills.resources" -> {
      use name <- result.try(parse(
        args,
        ["name"],
        decode.field("name", decode.string, decode.success),
      ))
      catalog.resources(snapshot, name) |> result.map(resources_json)
    }
    "skills.read" -> {
      let decoder = {
        use name <- decode.field("name", decode.string)
        use resource <- decode.optional_field(
          "resource",
          "SKILL.md",
          decode.string,
        )
        use offset <- decode.optional_field("offset", 0, decode.int)
        use limit <- decode.optional_field("limit", 16_384, decode.int)
        decode.success(#(name, resource, offset, limit))
      }
      use #(name, resource, offset, limit) <- result.try(parse(
        args,
        ["name", "resource", "offset", "limit"],
        decoder,
      ))
      use page <- result.try(catalog.read(
        snapshot,
        name,
        resource,
        offset,
        limit,
      ))
      case resource, offset, catalog.find_load(snapshot, name) {
        "SKILL.md", 0, Ok(load) -> {
          loaded(load)
          Ok(page_json(page, [#("skill", catalog.load_json(load))]))
        }
        _, _, _ -> Ok(page_json(page, []))
      }
    }
    _ -> Error("unknown skills host operation")
  }
}

pub fn activation_json(activation: catalog.Activation) -> json.Json {
  json.object([
    #("name", json.string(activation.name)),
    #("description", json.string(activation.description)),
    #("source", json.string(activation.source)),
    #("scope", json.string(catalog.scope_name(activation.scope))),
    #("arguments", json.string(activation.arguments)),
    #("instructions", json.string(activation.instructions)),
  ])
}

fn resources_json(resources: catalog.Resources) -> json.Json {
  json.object([
    #("resources", json.array(resources.names, json.string)),
    #("truncated", json.bool(resources.truncated)),
    #("diagnostics", json.array(resources.diagnostics, json.string)),
  ])
}

/// `extra` leads with what the kernel takes off before the model sees the page.
fn page_json(
  page: catalog.Page,
  extra: List(#(String, json.Json)),
) -> json.Json {
  json.object(
    list.append(extra, [
      #("path", json.string(page.path)),
      #("encoding", json.string(page.encoding)),
      #("content", json.string(page.content)),
      #("next_offset", json.int(page.next_offset)),
      #("truncated", json.bool(page.truncated)),
      #("size", json.int(page.size)),
    ]),
  )
}
