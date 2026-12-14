//// Session-scoped Python routes for resource subscriptions: a session
//// watches a resource of a configured server by URI, and stops.

import albedo_ext_mcp/channels_ledger
import albedo_ext_mcp/events_config
import albedo_ext_mcp/origin
import albedo_ext_mcp/resources_ledger.{type Subscription}
import albedo_sdk/editor_mcp
import albedo_sdk/host
import albedo_sdk/rpc
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/result
import gleam/string

pub fn handle(
  context: host.Context,
  method: String,
  args: Dynamic,
) -> Result(json.Json, #(String, String)) {
  route(context, method, args)
  |> result.map_error(fn(detail) { #("mcp", detail) })
}

fn route(
  context: host.Context,
  method: String,
  args: Dynamic,
) -> Result(json.Json, String) {
  case string.split_once(method, ".") {
    Ok(#(_, "subscriptions")) -> {
      use _ <- result.try(rpc.fields(
        args,
        [],
        "subscriptions takes no arguments",
      ))
      resources_ledger.list(context.storage, context.session)
      |> result.map(json.array(_, encode))
    }
    Ok(#(_, "subscribe")) -> {
      use #(server, uri) <- result.try(resource(
        args,
        "subscribe needs a server and a uri",
      ))
      use _ <- result.try(
        events_config.read(origin.ConfiguredServer(server), configured_only())
        |> result.map_error(fn(missing) {
          "MCP server "
          <> server
          <> " cannot be watched: "
          <> events_config.missing_text(missing)
        }),
      )
      resources_ledger.subscribe(context.storage, context.session, server, uri)
      |> result.map(encode)
    }
    Ok(#(_, "unsubscribe")) -> {
      use #(server, uri) <- result.try(resource(
        args,
        "unsubscribe needs a server and a uri",
      ))
      resources_ledger.unsubscribe(
        context.storage,
        context.session,
        server,
        uri,
      )
      |> result.map(json.bool)
    }
    _ -> Error("unknown MCP resources operation")
  }
}

/// Resource subscriptions take configured servers only, so no editor is
/// read.
fn configured_only() -> events_config.Editor {
  events_config.Editor(editor_mcp.no_servers(), fn(_) {
    Error("resource subscriptions take configured servers only")
  })
}

fn resource(
  args: Dynamic,
  missing: String,
) -> Result(#(String, String), String) {
  rpc.args(
    args,
    ["server", "uri"],
    {
      use server <- decode.field("server", decode.string)
      use uri <- decode.field("uri", decode.string)
      decode.success(#(server, uri))
    },
    missing,
  )
}

fn encode(subscription: Subscription) -> json.Json {
  json.object([
    #("server", json.string(subscription.server)),
    #("uri", json.string(subscription.uri)),
    #("status", json.string(channels_ledger.status_name(subscription.status))),
    #("detail", json.nullable(subscription.detail, json.string)),
    #("created_at", json.int(subscription.created_at)),
  ])
}
