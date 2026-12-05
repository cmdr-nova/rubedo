//// Session-scoped Python routes for channel subscriptions: a session opts
//// in to a configured channel server by name, and out again.

import albedo_ext_mcp/channels_config
import albedo_ext_mcp/channels_ledger.{type Subscription}
import albedo_sdk/host
import albedo_sdk/rpc
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/result
import gleam/string

pub fn handle(
  context: host.Context,
  method: String,
  args: Dynamic,
) -> Result(json.Json, #(String, String)) {
  rpc.serve(
    method,
    args,
    fn(method, args) {
      route(context, method, args)
      |> result.map_error(fn(detail) { #("mcp", detail) })
    },
    fn(failure) { failure },
  )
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
      channels_ledger.list(context.storage, context.session)
      |> result.map(json.array(_, encode))
    }
    Ok(#(_, "subscribe")) -> {
      use server <- result.try(server(args, "subscribe needs a server"))
      use _ <- result.try(offered(server))
      channels_ledger.subscribe(context.storage, context.session, server)
      |> result.map(encode)
    }
    Ok(#(_, "unsubscribe")) -> {
      use server <- result.try(server(args, "unsubscribe needs a server"))
      channels_ledger.unsubscribe(context.storage, context.session, server)
      |> result.map(json.bool)
    }
    _ -> Error("unknown MCP channels operation")
  }
}

fn server(args: Dynamic, missing: String) -> Result(String, String) {
  rpc.args(
    args,
    ["server"],
    decode.field("server", decode.string, decode.success),
    missing,
  )
}

/// Whether `server` is a configured server a session may listen to now, or
/// why not.
fn offered(server: String) -> Result(Nil, String) {
  use config <- result.try(channels_config.read())
  let named = fn(entry: #(String, String)) { entry.0 == server }
  case
    list.any(config.servers, fn(entry) { entry.name == server }),
    list.find(config.refused, named)
  {
    True, _ -> Ok(Nil)
    False, Ok(#(_, reason)) ->
      Error("MCP server " <> server <> " cannot be listened to: " <> reason)
    False, Error(Nil) ->
      Error(
        "MCP server "
        <> server
        <> " is not a configured channel: its saved settings need \"channel\": true",
      )
  }
}

fn encode(subscription: Subscription) -> json.Json {
  json.object([
    #("server", json.string(subscription.server)),
    #("status", json.string(channels_ledger.status_name(subscription.status))),
    #("detail", json.nullable(subscription.detail, json.string)),
    #("created_at", json.int(subscription.created_at)),
  ])
}
