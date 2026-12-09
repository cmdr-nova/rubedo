//// Kernel host route dispatch for the `macos_messages` namespace.

import albedo_bytes/scalars
import albedo_ext_macos_messages/bridge
import albedo_ext_macos_messages/config
import albedo_ext_macos_messages/guard.{type Guard}
import albedo_sdk/host
import albedo_sdk/rpc
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json.{type Json}
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const max_send_scalars = 4000

const max_key_scalars = 256

/// Dispatches a `macos_messages.*` kernel host call.
pub fn dispatch(
  send_guard: Guard,
  ctx: host.Context,
  method: String,
  arguments: Dynamic,
) -> Result(Json, #(String, String)) {
  use cfg <- result.try(
    config.load()
    |> result.map_error(fn(reason) { #("invalid", reason) }),
  )
  case method {
    "macos_messages.status" -> status(cfg, arguments)
    "macos_messages.contacts" -> contacts(cfg, arguments)
    "macos_messages.chats" -> chats(cfg, arguments)
    "macos_messages.read" -> read(cfg, arguments)
    "macos_messages.search" -> search(cfg, arguments)
    "macos_messages.send" -> send(send_guard, cfg, ctx.session, arguments)
    _ -> Error(#("unknown_method", "unknown macOS Messages operation"))
  }
}

fn status(
  cfg: config.Config,
  arguments: Dynamic,
) -> Result(Json, #(String, String)) {
  use _ <- result.try(decode_args(
    arguments,
    [],
    decode.success(Nil),
    "status takes no arguments",
  ))
  bridge.status(cfg) |> result.map_error(bridge_error)
}

fn contacts(
  cfg: config.Config,
  arguments: Dynamic,
) -> Result(Json, #(String, String)) {
  use #(limit, query) <- result.try(decode_args(
    arguments,
    ["limit", "query"],
    {
      use limit <- decode.optional_field("limit", 20, decode.int)
      use query <- decode.optional_field(
        "query",
        None,
        decode.optional(decode.string),
      )
      decode.success(#(limit, query))
    },
    "contacts takes optional limit (int) and query (string)",
  ))
  use limit <- result.try(validate_limit(limit, cfg.max_messages))
  bridge.contacts(cfg, limit, normalize_optional(query))
  |> result.map_error(bridge_error)
}

fn chats(
  cfg: config.Config,
  arguments: Dynamic,
) -> Result(Json, #(String, String)) {
  use #(limit, query) <- result.try(decode_args(
    arguments,
    ["limit", "query"],
    {
      use limit <- decode.optional_field("limit", 20, decode.int)
      use query <- decode.optional_field(
        "query",
        None,
        decode.optional(decode.string),
      )
      decode.success(#(limit, query))
    },
    "chats takes optional limit (int) and query (string)",
  ))
  use limit <- result.try(validate_limit(limit, cfg.max_messages))
  bridge.chats(cfg, limit, normalize_optional(query))
  |> result.map_error(bridge_error)
}

fn read(
  cfg: config.Config,
  arguments: Dynamic,
) -> Result(Json, #(String, String)) {
  use #(chat, limit, before, after) <- result.try(decode_args(
    arguments,
    ["chat", "limit", "before", "after"],
    {
      use chat <- decode.field("chat", decode.string)
      use limit <- decode.optional_field("limit", 20, decode.int)
      use before <- decode.optional_field(
        "before",
        None,
        decode.optional(decode.string),
      )
      use after <- decode.optional_field(
        "after",
        None,
        decode.optional(decode.string),
      )
      decode.success(#(chat, limit, before, after))
    },
    "read requires chat and takes optional limit, before, and after",
  ))
  use limit <- result.try(validate_limit(limit, cfg.max_messages))
  use read_target <- result.try(
    config.resolve_read_target(cfg, chat)
    |> result.map_error(fn(reason) { #("denied", reason) }),
  )
  bridge.read(
    cfg,
    read_target,
    limit,
    normalize_optional(before),
    normalize_optional(after),
  )
  |> result.map_error(bridge_error)
}

fn search(
  cfg: config.Config,
  arguments: Dynamic,
) -> Result(Json, #(String, String)) {
  use #(query, chat, limit) <- result.try(decode_args(
    arguments,
    ["query", "chat", "limit"],
    {
      use query <- decode.field("query", decode.string)
      use chat <- decode.optional_field(
        "chat",
        None,
        decode.optional(decode.string),
      )
      use limit <- decode.optional_field("limit", 20, decode.int)
      decode.success(#(query, chat, limit))
    },
    "search requires query and takes optional chat and limit",
  ))
  let trimmed = string.trim(query)
  use <- bool.guard(
    trimmed == "",
    Error(#("invalid", "search query must be nonempty")),
  )
  use limit <- result.try(validate_limit(limit, cfg.max_messages))
  use read_target <- result.try(case normalize_optional(chat) {
    None -> Ok(None)
    Some(value) ->
      config.resolve_read_target(cfg, value)
      |> result.map(Some)
      |> result.map_error(fn(reason) { #("denied", reason) })
  })
  bridge.search(cfg, trimmed, read_target, limit)
  |> result.map_error(bridge_error)
}

fn send(
  send_guard: Guard,
  cfg: config.Config,
  session: String,
  arguments: Dynamic,
) -> Result(Json, #(String, String)) {
  use #(to, text, service, key) <- result.try(decode_args(
    arguments,
    ["to", "text", "service", "key"],
    {
      use to <- decode.field("to", decode.string)
      use text <- decode.field("text", decode.string)
      use service <- decode.optional_field(
        "service",
        None,
        decode.optional(decode.string),
      )
      use key <- decode.optional_field(
        "key",
        None,
        decode.optional(decode.string),
      )
      decode.success(#(to, text, service, key))
    },
    "send requires to and text, with optional service and key",
  ))
  use _ <- result.try(validate_send_text(text))
  use key <- result.try(validate_key(key))
  use destination <- result.try(
    config.resolve_send_target(cfg, to, normalize_optional(service))
    |> result.map_error(fn(reason) { #("denied", reason) }),
  )
  let fingerprint = destination_fingerprint(destination, text)
  execute_guarded_send(
    send_guard,
    cfg,
    session,
    key,
    destination,
    text,
    fingerprint,
  )
}

fn execute_guarded_send(
  send_guard: Guard,
  cfg: config.Config,
  session: String,
  key: Option(String),
  destination: config.SendDestination,
  text: String,
  fingerprint: String,
) -> Result(Json, #(String, String)) {
  use reservation <- result.try(
    guard.request_send(
      send_guard,
      cfg.max_sends_per_hour,
      session,
      key,
      fingerprint,
    )
    |> result.map_error(fn(reason) { #("unavailable", reason) }),
  )
  case reservation {
    guard.Cached(receipt) -> Ok(receipt)
    guard.PreviousUncertain(reason) -> Error(#("conflict", reason))
    guard.KeyConflict ->
      Error(#(
        "conflict",
        "send key was already used for a different recipient or message",
      ))
    guard.InFlight ->
      Error(#("conflict", "a send with this key is already in progress"))
    guard.RateLimited(limit) ->
      Error(#(
        "overloaded",
        "hourly macOS Messages send limit reached ("
          <> int.to_string(limit)
          <> " per hour)",
      ))
    guard.Proceed(slot_ms) ->
      finish_send(
        send_guard,
        session,
        key,
        slot_ms,
        destination,
        text,
        fingerprint,
      )
  }
}

fn finish_send(
  send_guard: Guard,
  session: String,
  key: Option(String),
  slot_ms: Int,
  destination: config.SendDestination,
  text: String,
  fingerprint: String,
) -> Result(Json, #(String, String)) {
  case bridge.send(destination, text) {
    Ok(receipt) -> {
      guard.record_sent(send_guard, session, key, fingerprint, receipt)
      Ok(receipt)
    }
    Error(bridge.Definite(code, message)) -> {
      guard.release_send(send_guard, session, key, slot_ms)
      Error(#(code, message))
    }
    Error(bridge.Uncertain(code, message)) -> {
      guard.record_uncertain(send_guard, session, key, fingerprint, message)
      Error(#(code, message))
    }
  }
}

fn decode_args(
  arguments: Dynamic,
  keys: List(String),
  decoder: decode.Decoder(a),
  message: String,
) -> Result(a, #(String, String)) {
  rpc.args(arguments, keys, decoder, message)
  |> result.map_error(fn(reason) { #("invalid", reason) })
}

fn validate_limit(limit: Int, maximum: Int) -> Result(Int, #(String, String)) {
  use <- bool.guard(limit >= 1 && limit <= maximum, Ok(limit))
  Error(#("invalid", "limit must be between 1 and " <> int.to_string(maximum)))
}

fn validate_send_text(text: String) -> Result(Nil, #(String, String)) {
  use <- bool.guard(
    string.trim(text) == "",
    Error(#("invalid", "send requires nonblank text")),
  )
  case scalars.length(text) <= max_send_scalars {
    True -> Ok(Nil)
    False ->
      Error(#(
        "invalid",
        "message text exceeds "
          <> int.to_string(max_send_scalars)
          <> " characters",
      ))
  }
}

fn validate_key(
  key: Option(String),
) -> Result(Option(String), #(String, String)) {
  case key {
    None -> Ok(None)
    Some(value) -> {
      let trimmed = string.trim(value)
      use <- bool.guard(
        trimmed == "",
        Error(#("invalid", "send key must be nonempty")),
      )
      case scalars.length(trimmed) <= max_key_scalars {
        True -> Ok(Some(trimmed))
        False ->
          Error(#(
            "invalid",
            "send key exceeds "
              <> int.to_string(max_key_scalars)
              <> " characters",
          ))
      }
    }
  }
}

fn normalize_optional(value: Option(String)) -> Option(String) {
  case value {
    Some(text) ->
      case string.trim(text) {
        "" -> None
        trimmed -> Some(trimmed)
      }
    None -> None
  }
}

fn destination_fingerprint(
  destination: config.SendDestination,
  text: String,
) -> String {
  let target_part = case destination {
    config.ToChat(guid) -> "chat:" <> guid
    config.ToHandle(handle, None) -> "handle:" <> handle <> ":"
    config.ToHandle(handle, Some(service)) ->
      "handle:" <> handle <> ":" <> service
  }
  target_part <> "\u{0000}" <> text
}

fn bridge_error(error: bridge.BridgeError) -> #(String, String) {
  case error {
    bridge.Definite(code, message) -> #(code, message)
    bridge.Uncertain(code, message) -> #(code, message)
  }
}
