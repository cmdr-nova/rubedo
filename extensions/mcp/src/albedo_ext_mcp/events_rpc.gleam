//// Session-scoped Python routes for Events subscriptions. Discovery and a
//// null-cursor start in the subscription's delivery mode, a poll or a
//// confirmed stream, validate the remote contract before it is saved.

import albedo_ext_mcp/client
import albedo_ext_mcp/endpoint
import albedo_ext_mcp/events_config
import albedo_ext_mcp/events_ledger
import albedo_ext_mcp/events_wire
import albedo_ext_mcp/identity
import albedo_model as types
import albedo_sdk/host
import albedo_sdk/input
import albedo_sdk/rpc
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// The routes of a composition. Filter decisions use the extension inbox and
/// the session's deliverable check.
pub fn handler(
  inbox: input.Inbox,
  deliverable: events_ledger.Deliverable,
) -> fn(host.Context, String, Dynamic) -> Result(json.Json, #(String, String)) {
  fn(context, method, args) {
    handle(context, inbox, deliverable, method, args)
  }
}

fn handle(
  context: host.Context,
  inbox: input.Inbox,
  deliverable: events_ledger.Deliverable,
  method: String,
  args: Dynamic,
) -> Result(json.Json, #(String, String)) {
  route(context, inbox, deliverable, method, args)
  |> result.map_error(fn(detail) { #("mcp", detail) })
}

fn route(
  context: host.Context,
  inbox: input.Inbox,
  deliverable: events_ledger.Deliverable,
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
      events_config.with_endpoint(
        server,
        identity.of(context.storage, context.session),
        fn(_, connection) {
          events_wire.list(connection.client, connection.call_timeout)
          |> result.map(fn(events) { json.array(events, encode_descriptor) })
          |> result.map_error(events_wire.failure_text)
        },
      )
    }
    Ok(#(_, "set_filter")) -> set_filter(context, args)
    Ok(#(_, "clear_filter")) -> {
      use id <- result.try(
        decode.run(args, decode.field("id", decode.string, decode.success))
        |> result.replace_error("clear_filter needs a subscription id"),
      )
      events_ledger.clear_filter(context.storage, context.session, id)
      |> result.map(encode_subscription)
    }
    Ok(#(_, "decide")) -> decide(context, inbox, deliverable, args)
    Ok(#(_, "filter_lost")) -> filter_lost(context, inbox, args)
    Ok(#(_, "subscribe")) -> subscribe(context, args)
    _ -> Error("unknown MCP Events operation")
  }
}

/// The kernel installed a filter, or reports that it kept none: `source` is
/// what the subscription saves for display and reinstall.
fn set_filter(
  context: host.Context,
  args: Dynamic,
) -> Result(json.Json, String) {
  let decoder = {
    use id <- decode.field("id", decode.string)
    use source <- decode.optional_field(
      "source",
      None,
      decode.optional(decode.string),
    )
    decode.success(#(id, source))
  }
  use #(id, source) <- result.try(
    decode.run(args, decoder)
    |> result.replace_error("set_filter needs a subscription id"),
  )
  events_ledger.set_filter(context.storage, context.session, id, source)
  |> result.map(encode_subscription)
}

/// The kernel's filter kept some of the held events, and the call commits
/// that decision.
fn decide(
  context: host.Context,
  inbox: input.Inbox,
  deliverable: events_ledger.Deliverable,
  args: Dynamic,
) -> Result(json.Json, String) {
  let decoder = {
    use id <- decode.field("id", decode.string)
    use nonce <- decode.field("nonce", decode.string)
    use keep <- decode.field("keep", decode.list(decode.string))
    decode.success(#(id, nonce, keep))
  }
  use #(id, nonce, keep) <- result.try(
    decode.run(args, decoder)
    |> result.replace_error(
      "decide needs an id, a nonce, and the kept event ids",
    ),
  )
  events_ledger.decide(
    context.storage,
    inbox,
    deliverable,
    context.session,
    id,
    nonce,
    keep,
  )
  |> result.map(encode_subscription)
}

/// The kernel no longer holds a subscription's filter, so it is paused and
/// the session is told how to install it again.
fn filter_lost(
  context: host.Context,
  inbox: input.Inbox,
  args: Dynamic,
) -> Result(json.Json, String) {
  let decoder = {
    use id <- decode.field("id", decode.string)
    use reason <- decode.field("reason", decode.string)
    decode.success(#(id, reason))
  }
  use #(id, reason) <- result.try(
    decode.run(args, decoder)
    |> result.replace_error("filter_lost needs an id and a reason"),
  )
  events_ledger.filter_lost(context.storage, inbox, context.session, id, reason)
  |> result.map(encode_subscription)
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
  case string.code_unit_size(argument_text) <= 16_384 && valid_age(max_age_ms) {
    False ->
      Error("arguments exceed 16 KiB or max_age_ms is outside 0..2678400000")
    True ->
      events_config.with_endpoint(
        server,
        identity.of(context.storage, context.session),
        fn(config, connection) {
          use descriptors <- result.try(
            events_wire.list(connection.client, connection.call_timeout)
            |> result.map_error(events_wire.failure_text),
          )
          use descriptor <- result.try(
            list.find(descriptors, fn(event) { event.name == name })
            |> result.replace_error("unknown MCP event type"),
          )
          use delivery <- result.try(
            events_wire.delivery(descriptor)
            |> result.replace_error(
              "this event type offers neither push nor poll delivery",
            ),
          )
          use bootstrap <- result.try(
            bootstrap(connection, descriptor, delivery, arguments, max_age_ms)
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
          json.object([
            #("delivery", json.string(events_wire.delivery_name(delivery))),
            ..subscription_fields(subscription)
          ])
        },
      )
  }
}

/// The position a new subscription starts from, read the way it is
/// delivered: a null-cursor poll, or a stream opened from null and cancelled
/// once confirmed. The stream's batch is due at once, so the daemon's own
/// stream opens from that position without waiting.
fn bootstrap(
  connection: endpoint.Endpoint,
  descriptor: events_wire.Descriptor,
  delivery: events_wire.Delivery,
  arguments: Dynamic,
  max_age_ms: Option(Int),
) -> Result(events_wire.Batch, client.Failure) {
  case delivery {
    events_wire.Poll ->
      events_wire.poll(
        connection.client,
        descriptor,
        arguments,
        None,
        max_age_ms,
        connection.call_timeout,
      )
    events_wire.Push -> {
      use #(stream, batch) <- result.map(events_wire.stream(
        connection.client,
        descriptor,
        arguments,
        None,
        max_age_ms,
        connection.call_timeout,
      ))
      events_wire.close(stream, "the subscription is saved")
      events_wire.Batch(..batch, next_poll_ms: 0)
    }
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
  json.object(subscription_fields(sub))
}

/// A subscription as the routes report it. Which mode delivers it is chosen
/// each time the daemon opens it, so only `subscribe` reports one.
fn subscription_fields(
  sub: events_ledger.Subscription,
) -> List(#(String, json.Json)) {
  [
    #("id", json.string(sub.id)),
    #("server", json.string(sub.server)),
    #("name", json.string(sub.name)),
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
    #("filtered", json.bool(sub.filtered)),
    #("filter", json.nullable(sub.filter, json.string)),
  ]
}
