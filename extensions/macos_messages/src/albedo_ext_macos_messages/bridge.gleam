//// Runs the one-shot `albedo_macos_messages.py` helper and enforces scope on
//// both outbound requests and returned chat/message rows.

import albedo_ext_macos_messages/config.{
  type Config, type ReadTarget, type SendDestination,
}
import albedo_ext_macos_messages/target
import albedo_sdk/helper
import albedo_sdk/platform
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const helper_script = "albedo_macos_messages.py"

const helper_label = "macos-messages"

const helper_timeout_ms = 15_000

/// Typed error returned by the helper bridge.
pub type BridgeError {
  /// Definite pre-send refusal (permission denied, missing target, invalid input).
  Definite(code: String, message: String)
  /// Uncertain failure (timeout, crash, invalid output after send started).
  Uncertain(code: String, message: String)
}

/// Runs a `status` probe and augments it with configured scope metadata.
pub fn status(cfg: Config) -> Result(Json, BridgeError) {
  use db_path <- result.try(database_path(cfg))
  let payload =
    json.object([
      #("op", json.string("status")),
      #("db_path", json.string(db_path)),
    ])
  use raw <- result.try(call_helper(payload))
  use #(path, db_readable, db_error, osascript_ok) <- result.map(decode_status(
    raw,
  ))
  json.object([
    #("platform", json.string(platform.name(platform.MacOS))),
    #("db_path", json.string(path)),
    #("db_readable", json.bool(db_readable)),
    #("db_error", json.nullable(db_error, json.string)),
    #("osascript_available", json.bool(osascript_ok)),
    #("read_scope", json.string(config.read_scope_name(cfg.read_scope))),
    #("send_scope", json.string(config.send_scope_name(cfg.send_scope))),
    #("allow_read_aliases", json.array(dict.keys(cfg.allow_read), json.string)),
    #("allow_send_aliases", json.array(dict.keys(cfg.allow_send), json.string)),
    #("max_messages", json.int(cfg.max_messages)),
    #("max_sends_per_hour", json.int(cfg.max_sends_per_hour)),
  ])
}

/// Lists in-scope chats and re-verifies every returned row against `cfg`.
pub fn chats(
  cfg: Config,
  limit: Int,
  query: Option(String),
) -> Result(Json, BridgeError) {
  use db_path <- result.try(database_path(cfg))
  let payload =
    json.object([
      #("op", json.string("chats")),
      #("db_path", json.string(db_path)),
      #("limit", json.int(limit)),
      #("query", json.nullable(query, json.string)),
      #("scope", encode_read_scope(cfg)),
    ])
  use raw <- result.try(call_helper(payload))
  use items <- result.map(decode_chats(raw))
  let filtered =
    items
    |> list.filter(fn(chat) {
      config.chat_readable(cfg, chat.guid, chat.identifier, chat.is_group)
    })
    |> list.take(limit)
    |> list.map(encode_chat(cfg, _))
  json.array(filtered, fn(item) { item })
}

/// Reads messages from one authorized target and re-verifies chat scope.
pub fn read(
  cfg: Config,
  read_target: ReadTarget,
  limit: Int,
  before: Option(String),
  after: Option(String),
) -> Result(Json, BridgeError) {
  use db_path <- result.try(database_path(cfg))
  let payload =
    json.object(
      list.flatten([
        [
          #("op", json.string("read")),
          #("db_path", json.string(db_path)),
          #("limit", json.int(limit)),
          #("before", json.nullable(before, json.string)),
          #("after", json.nullable(after, json.string)),
          #("scope", encode_read_scope(cfg)),
        ],
        target_fields(read_target),
      ]),
    )
  use raw <- result.try(call_helper(payload))
  use #(chat, messages) <- result.try(decode_read(raw))
  case config.chat_readable(cfg, chat.guid, chat.identifier, chat.is_group) {
    False ->
      Error(Definite(
        "denied",
        "chat is outside the configured macos-messages readScope",
      ))
    True ->
      Ok(
        json.object([
          #("chat", encode_chat_header(cfg, chat)),
          #("messages", json.array(messages, encode_message)),
        ]),
      )
  }
}

/// Searches messages across in-scope chats (or one authorized chat).
pub fn search(
  cfg: Config,
  query: String,
  read_target: Option(ReadTarget),
  limit: Int,
) -> Result(Json, BridgeError) {
  use db_path <- result.try(database_path(cfg))
  let extra = case read_target {
    Some(value) -> target_fields(value)
    None -> []
  }
  let payload =
    json.object(
      list.flatten([
        [
          #("op", json.string("search")),
          #("db_path", json.string(db_path)),
          #("query", json.string(query)),
          #("limit", json.int(limit)),
          #("scope", encode_read_scope(cfg)),
        ],
        extra,
      ]),
    )
  use raw <- result.try(call_helper(payload))
  use matches <- result.map(decode_matches(raw))
  let filtered =
    matches
    |> list.filter(fn(item) {
      let #(identifier, is_group) = parse_guid_parts(item.chat_guid)
      config.chat_readable(cfg, item.chat_guid, identifier, is_group)
    })
    |> list.take(limit)
  json.array(filtered, encode_message)
}

/// Sends one message via `Messages.app` AppleScript.
pub fn send(
  destination: SendDestination,
  text: String,
) -> Result(Json, BridgeError) {
  let #(target_kind, target_value, service) = case destination {
    config.ToChat(guid) -> #("chat", guid, None)
    config.ToHandle(handle, svc) -> #("handle", handle, svc)
  }
  let payload =
    json.object([
      #("op", json.string("send")),
      #("target_kind", json.string(target_kind)),
      #("target", json.string(target_value)),
      #("service", json.nullable(service, json.string)),
      #("text", json.string(text)),
    ])
  use raw <- result.try(call_helper(payload))
  use #(sent_kind, sent_target, sent_service) <- result.map(decode_send(raw))
  json.object([
    #("sent", json.bool(True)),
    #("target_kind", json.string(sent_kind)),
    #("target", json.string(sent_target)),
    #("service", json.string(sent_service)),
  ])
}

fn database_path(cfg: Config) -> Result(String, BridgeError) {
  config.effective_database_path(cfg)
  |> result.map_error(Definite("unavailable", _))
}

fn target_fields(read_target: ReadTarget) -> List(#(String, Json)) {
  case read_target {
    config.ByChatGuid(guid) -> [#("chat_guid", json.string(guid))]
    config.ByHandle(handle) -> [#("handle", json.string(handle))]
    config.ByGroupId(id) -> [#("group_id", json.string(id))]
  }
}

fn encode_read_scope(cfg: Config) -> Json {
  let #(handles, guids, group_ids) =
    dict.values(cfg.allow_read)
    |> list.fold(#([], [], []), fn(acc, entry) {
      case entry {
        target.DirectHandle(normalized, _) -> #(
          [normalized, ..acc.0],
          acc.1,
          acc.2,
        )
        target.ChatGuid(guid, _) -> #(acc.0, [guid, ..acc.1], acc.2)
        target.GroupChatId(id) -> #(acc.0, acc.1, [id, ..acc.2])
      }
    })
  json.object([
    #("mode", json.string(config.read_scope_name(cfg.read_scope))),
    #("handles", json.array(handles, json.string)),
    #("guids", json.array(guids, json.string)),
    #("group_ids", json.array(group_ids, json.string)),
  ])
}

fn call_helper(payload: Json) -> Result(Dynamic, BridgeError) {
  let request = json.to_string(payload)
  case helper.run(helper_script, helper_label, request, helper_timeout_ms) {
    helper.Exited(0, output) -> parse_envelope(output)
    helper.Exited(_, output) ->
      case parse_envelope(output) {
        Error(error) -> Error(error)
        Ok(_) ->
          Error(Uncertain("failed", "macOS Messages helper exited unexpectedly"))
      }
    helper.TimedOut ->
      Error(Uncertain(
        "timeout",
        "macOS Messages helper timed out; inspect Messages before retrying",
      ))
    helper.Overflowed(_) ->
      Error(Definite(
        "overloaded",
        "macOS Messages response exceeded the size limit; request fewer messages",
      ))
    helper.StartFailed(reason) -> Error(Definite("unavailable", reason))
  }
}

fn parse_envelope(output: String) -> Result(Dynamic, BridgeError) {
  let decoder = {
    use ok <- decode.field("ok", decode.bool)
    case ok {
      True -> {
        use data <- decode.field("data", decode.dynamic)
        decode.success(Ok(data))
      }
      False -> {
        use code <- decode.optional_field("code", "helper_error", decode.string)
        use message <- decode.optional_field(
          "message",
          "macOS Messages helper failed",
          decode.string,
        )
        decode.success(Error(classify_helper_error(code, message)))
      }
    }
  }
  case json.parse(output, decoder) {
    Ok(Ok(data)) -> Ok(data)
    Ok(Error(error)) -> Error(error)
    Error(_) ->
      Error(Uncertain("failed", "macOS Messages helper returned invalid JSON"))
  }
}

fn classify_helper_error(code: String, message: String) -> BridgeError {
  case code {
    "send_timeout" -> Uncertain("timeout", message)
    "permission_denied" | "automation_denied" -> Definite("denied", message)
    "chat_not_found" | "target_not_found" | "db_missing" ->
      Definite("not_found", message)
    "invalid_timestamp"
    | "invalid_query"
    | "invalid_send"
    | "invalid_request" -> Definite("invalid", message)
    "unknown_op" -> Definite("unknown_method", message)
    "db_error" | "account_unavailable" -> Definite("unavailable", message)
    _ -> Definite("failed", message)
  }
}

// ---- Decoders and encoders for helper payloads ------------------------------

type ChatSummary {
  ChatSummary(
    guid: String,
    identifier: String,
    display_name: String,
    service: String,
    is_group: Bool,
    participants: List(String),
    last_message_at: Option(String),
    last_message_preview: Option(String),
  )
}

type Attachment {
  Attachment(name: String, mime_type: String, bytes: Int)
}

type Reaction {
  Reaction(action: String, kind: String, target_guid: Option(String))
}

type MessageEntry {
  MessageEntry(
    guid: String,
    chat_guid: String,
    sender: String,
    is_from_me: Bool,
    timestamp: Option(String),
    text: String,
    attachments: List(Attachment),
    reaction: Option(Reaction),
    reply_to_guid: Option(String),
  )
}

fn decode_status(
  raw: Dynamic,
) -> Result(#(String, Bool, Option(String), Bool), BridgeError) {
  let decoder = {
    use path <- decode.field("db_path", decode.string)
    use readable <- decode.field("db_readable", decode.bool)
    use err <- decode.optional_field(
      "db_error",
      None,
      decode.optional(decode.string),
    )
    use osascript <- decode.field("osascript_available", decode.bool)
    decode.success(#(path, readable, err, osascript))
  }
  decode.run(raw, decoder)
  |> result.replace_error(Uncertain(
    "failed",
    "unexpected status payload from helper",
  ))
}

fn decode_chats(raw: Dynamic) -> Result(List(ChatSummary), BridgeError) {
  let decoder = decode.at(["chats"], decode.list(chat_summary_decoder()))
  decode.run(raw, decoder)
  |> result.replace_error(Uncertain(
    "failed",
    "unexpected chats payload from helper",
  ))
}

fn decode_read(
  raw: Dynamic,
) -> Result(#(ChatSummary, List(MessageEntry)), BridgeError) {
  let decoder = {
    use chat <- decode.field("chat", chat_header_decoder())
    use messages <- decode.field("messages", decode.list(message_decoder()))
    decode.success(#(chat, messages))
  }
  decode.run(raw, decoder)
  |> result.replace_error(Uncertain(
    "failed",
    "unexpected read payload from helper",
  ))
}

fn decode_matches(raw: Dynamic) -> Result(List(MessageEntry), BridgeError) {
  let decoder = decode.at(["matches"], decode.list(message_decoder()))
  decode.run(raw, decoder)
  |> result.replace_error(Uncertain(
    "failed",
    "unexpected search payload from helper",
  ))
}

fn decode_send(raw: Dynamic) -> Result(#(String, String, String), BridgeError) {
  let decoder = {
    use kind <- decode.field("target_kind", decode.string)
    use target_value <- decode.field("target", decode.string)
    use service <- decode.field("service", decode.string)
    decode.success(#(kind, target_value, service))
  }
  decode.run(raw, decoder)
  |> result.replace_error(Uncertain(
    "failed",
    "unexpected send payload from helper",
  ))
}

fn chat_header_decoder() -> decode.Decoder(ChatSummary) {
  use guid <- decode.field("guid", decode.string)
  use identifier <- decode.field("identifier", decode.string)
  use display_name <- decode.field("display_name", decode.string)
  use service <- decode.field("service", decode.string)
  use is_group <- decode.field("is_group", decode.bool)
  use participants <- decode.field("participants", decode.list(decode.string))
  decode.success(ChatSummary(
    guid:,
    identifier:,
    display_name:,
    service:,
    is_group:,
    participants:,
    last_message_at: None,
    last_message_preview: None,
  ))
}

fn chat_summary_decoder() -> decode.Decoder(ChatSummary) {
  use header <- decode.then(chat_header_decoder())
  use last_message_at <- decode.optional_field(
    "last_message_at",
    None,
    decode.optional(decode.string),
  )
  use last_message_preview <- decode.optional_field(
    "last_message_preview",
    None,
    decode.optional(decode.string),
  )
  decode.success(ChatSummary(..header, last_message_at:, last_message_preview:))
}

fn attachment_decoder() -> decode.Decoder(Attachment) {
  use name <- decode.field("name", decode.string)
  use mime_type <- decode.field("mime_type", decode.string)
  use bytes <- decode.field("bytes", decode.int)
  decode.success(Attachment(name:, mime_type:, bytes:))
}

fn reaction_decoder() -> decode.Decoder(Reaction) {
  use action <- decode.field("action", decode.string)
  use kind <- decode.field("kind", decode.string)
  use target_guid <- decode.optional_field(
    "target_guid",
    None,
    decode.optional(decode.string),
  )
  decode.success(Reaction(action:, kind:, target_guid:))
}

fn message_decoder() -> decode.Decoder(MessageEntry) {
  use guid <- decode.field("guid", decode.string)
  use chat_guid <- decode.field("chat_guid", decode.string)
  use sender <- decode.field("sender", decode.string)
  use is_from_me <- decode.field("is_from_me", decode.bool)
  use timestamp <- decode.optional_field(
    "timestamp",
    None,
    decode.optional(decode.string),
  )
  use text <- decode.field("text", decode.string)
  use attachments <- decode.optional_field(
    "attachments",
    [],
    decode.list(attachment_decoder()),
  )
  use reaction <- decode.optional_field(
    "reaction",
    None,
    decode.optional(reaction_decoder()),
  )
  use reply_to_guid <- decode.optional_field(
    "reply_to_guid",
    None,
    decode.optional(decode.string),
  )
  decode.success(MessageEntry(
    guid:,
    chat_guid:,
    sender:,
    is_from_me:,
    timestamp:,
    text:,
    attachments:,
    reaction:,
    reply_to_guid:,
  ))
}

fn encode_chat(cfg: Config, chat: ChatSummary) -> Json {
  json.object([
    #("guid", json.string(chat.guid)),
    #("identifier", json.string(chat.identifier)),
    #(
      "alias",
      json.nullable(
        config.alias_for_chat(cfg, chat.guid, chat.identifier, chat.is_group),
        json.string,
      ),
    ),
    #("display_name", json.string(chat.display_name)),
    #("service", json.string(chat.service)),
    #("is_group", json.bool(chat.is_group)),
    #("participants", json.array(chat.participants, json.string)),
    #("last_message_at", json.nullable(chat.last_message_at, json.string)),
    #(
      "last_message_preview",
      json.nullable(chat.last_message_preview, json.string),
    ),
  ])
}

fn encode_chat_header(cfg: Config, chat: ChatSummary) -> Json {
  json.object([
    #("guid", json.string(chat.guid)),
    #("identifier", json.string(chat.identifier)),
    #(
      "alias",
      json.nullable(
        config.alias_for_chat(cfg, chat.guid, chat.identifier, chat.is_group),
        json.string,
      ),
    ),
    #("display_name", json.string(chat.display_name)),
    #("service", json.string(chat.service)),
    #("is_group", json.bool(chat.is_group)),
    #("participants", json.array(chat.participants, json.string)),
  ])
}

fn encode_message(entry: MessageEntry) -> Json {
  let base = [
    #("guid", json.string(entry.guid)),
    #("chat_guid", json.string(entry.chat_guid)),
    #("sender", json.string(entry.sender)),
    #("is_from_me", json.bool(entry.is_from_me)),
    #("timestamp", json.nullable(entry.timestamp, json.string)),
    #("text", json.string(entry.text)),
    #("attachments", json.array(entry.attachments, encode_attachment)),
  ]
  let with_reaction = case entry.reaction {
    None -> base
    Some(reaction) ->
      list.append(base, [#("reaction", encode_reaction(reaction))])
  }
  let with_reply = case entry.reply_to_guid {
    None -> with_reaction
    Some(guid) ->
      list.append(with_reaction, [#("reply_to_guid", json.string(guid))])
  }
  json.object(with_reply)
}

fn encode_attachment(attachment: Attachment) -> Json {
  json.object([
    #("name", json.string(attachment.name)),
    #("mime_type", json.string(attachment.mime_type)),
    #("bytes", json.int(attachment.bytes)),
  ])
}

fn encode_reaction(reaction: Reaction) -> Json {
  json.object([
    #("action", json.string(reaction.action)),
    #("kind", json.string(reaction.kind)),
    #("target_guid", json.nullable(reaction.target_guid, json.string)),
  ])
}

fn parse_guid_parts(guid: String) -> #(String, Bool) {
  case string.split_once(guid, ";+;") {
    Ok(#(_, identifier)) -> #(identifier, True)
    Error(_) ->
      case string.split_once(guid, ";-;") {
        Ok(#(_, identifier)) -> #(identifier, False)
        Error(_) -> #(guid, False)
      }
  }
}
