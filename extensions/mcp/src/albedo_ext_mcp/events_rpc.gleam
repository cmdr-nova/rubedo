//// Session-scoped Python routes for poll subscriptions. Discovery and the
//// first null-cursor poll validate the remote contract before it is saved.

import albedo_ext_mcp/events_config
import albedo_ext_mcp/events_ledger
import albedo_ext_mcp/events_wire
import albedo_model as types
import albedo_sdk/host
import albedo_sdk/rpc
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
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
      use subscriptions <- result.map(events_ledger.list(
        context.storage,
        context.session,
      ))
      json.array(subscriptions, encode_subscription)
    }
    Ok(#(_, "unsubscribe")) -> {
      use id <- result.try(rpc.args(
        args,
        ["id"],
        decode.field("id", decode.string, decode.success),
        "unsubscribe needs a subscription id",
      ))
      events_ledger.remove(context.storage, context.session, id)
      |> result.map(json.bool)
    }
    Ok(#(_, "resume")) -> {
      use id <- result.try(rpc.args(
        args,
        ["id"],
        decode.field("id", decode.string, decode.success),
        "resume needs a subscription id",
      ))
      use found <- result.try(events_ledger.get(
        context.storage,
        context.session,
        id,
      ))
      use saved <- result.try(option.to_result(
        found,
        "unknown MCP subscription",
      ))
      use config <- result.try(events_config.read(saved.server))
      events_ledger.resume(
        context.storage,
        context.session,
        id,
        config.fingerprint,
      )
      |> result.map(encode_subscription)
    }
    Ok(#(_, "list")) -> {
      use server <- result.try(rpc.args(
        args,
        ["server"],
        decode.field("server", decode.string, decode.success),
        "events.list needs a server",
      ))
      events_config.with_endpoint(server, fn(_, connection) {
        events_wire.list(connection.client, connection.call_timeout)
        |> result.map(fn(events) { json.array(events, encode_descriptor) })
        |> result.map_error(events_wire.failure_text)
      })
    }
    Ok(#(_, "subscribe")) -> subscribe(context, args)
    _ -> Error("unknown MCP Events operation")
  }
}

fn subscribe(
  context: host.Context,
  args: Dynamic,
) -> Result(json.Json, String) {
  let decoder = {
    use server <- decode.field("server", decode.string)
    use name <- decode.field("name", decode.string)
    use arguments <- decode.field("arguments", decode.dynamic)
    use max_age_ms <- decode.optional_field(
      "max_age_ms",
      None,
      decode.optional(decode.int),
    )
    decode.success(#(server, name, arguments, max_age_ms))
  }
  use #(server, name, arguments, max_age_ms) <- result.try(rpc.args(
    args,
    ["server", "name", "arguments", "max_age_ms"],
    decoder,
    "subscribe needs server, name, and object arguments",
  ))
  use _ <- result.try(
    decode.run(arguments, decode.dict(decode.string, decode.dynamic))
    |> result.replace_error("subscription arguments must be an object"),
  )
  use limits <- result.try(events_config.limits())
  let argument_text = types.encode_value(arguments) |> json.to_string
  case string.byte_size(argument_text) <= 16_384 && valid_age(max_age_ms) {
    False ->
      Error("arguments exceed 16 KiB or max_age_ms is outside 0..2678400000")
    True ->
      events_config.with_endpoint(server, fn(config, connection) {
        use descriptors <- result.try(
          events_wire.list(connection.client, connection.call_timeout)
          |> result.map_error(events_wire.failure_text),
        )
        use descriptor <- result.try(
          list.find(descriptors, fn(event) { event.name == name })
          |> result.replace_error("unknown MCP event type"),
        )
        case list.contains(descriptor.delivery, "poll") {
          False -> Error("this event type does not support poll delivery")
          True -> {
            use bootstrap <- result.try(
              events_wire.poll(
                connection.client,
                descriptor,
                arguments,
                None,
                max_age_ms,
                connection.call_timeout,
              )
              |> result.map_error(events_wire.failure_text),
            )
            use subscription <- result.map(events_ledger.create(
              context.storage,
              context.session,
              server,
              config.fingerprint,
              name,
              argument_text,
              max_age_ms,
              bootstrap,
              limits,
            ))
            encode_subscription(subscription)
          }
        }
      })
  }
}

fn valid_age(age: Option(Int)) -> Bool {
  case age {
    None -> True
    Some(ms) -> ms >= 0 && ms <= 2_678_400_000
  }
}

fn encode_descriptor(event: events_wire.Descriptor) -> json.Json {
  json.object([
    #("name", json.string(event.name)),
    #("description", json.string(event.description)),
    #("delivery", json.array(event.delivery, json.string)),
    #("inputSchema", types.encode_value(event.input_schema)),
    #("payloadSchema", types.encode_value(event.payload_schema)),
  ])
}

fn encode_subscription(sub: events_ledger.Subscription) -> json.Json {
  json.object([
    #("id", json.string(sub.id)),
    #("server", json.string(sub.server)),
    #("name", json.string(sub.name)),
    #("delivery", json.string("poll")),
    #(
      "arguments",
      json.parse(sub.arguments, decode.dynamic)
        |> result.map(types.encode_value)
        |> result.unwrap(json.null()),
    ),
    #("cursor", json.nullable(sub.cursor, json.string)),
    #("max_age_ms", json.nullable(sub.max_age_ms, json.int)),
    #("next_at", json.int(sub.next_at)),
    #("status", json.string(events_ledger.status_name(sub.status))),
    #("detail", json.nullable(sub.detail, json.string)),
    #("truncated", json.bool(sub.truncated)),
  ])
}
