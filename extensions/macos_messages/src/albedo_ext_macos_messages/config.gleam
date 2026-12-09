//// Configuration, live status, and read/send scope policy for macOS Messages.

import albedo_env
import albedo_ext_macos_messages/target.{type Target}
import albedo_file
import albedo_file/info
import albedo_sdk/settings
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// Which chats the plugin may list, read, and search.
pub type ReadScope {
  /// Only chats matching `allow_read` (default, fail-closed).
  ReadAllowlist
  /// All 1:1 chats, plus any group chat listed in `allow_read`.
  ReadDirect
  /// All 1:1 and group chats.
  ReadAll
}

/// Which targets the plugin may send messages to as the signed-in user.
pub type SendScope {
  /// Outbound sending disabled (default, fail-closed).
  SendDisabled
  /// Only targets matching `allow_send`.
  SendAllowlist
  /// Any 1:1 recipient or 1:1 chat, excluding group chats.
  SendDirect
  /// Any 1:1 recipient or existing 1:1/group chat.
  SendAll
}

/// Validated extension settings loaded from the `macos-messages` section.
pub type Config {
  Config(
    read_scope: ReadScope,
    send_scope: SendScope,
    allow_read: Dict(String, Target),
    allow_send: Dict(String, Target),
    max_messages: Int,
    max_sends_per_hour: Int,
    database_path: Option(String),
    address_book_path: Option(String),
  )
}

/// Authorized target for a `read` or scoped `search` call.
pub type ReadTarget {
  ByChatGuid(guid: String)
  ByHandle(handle: String)
  ByGroupId(identifier: String)
}

/// Authorized target for an outbound `send` call.
pub type SendDestination {
  ToChat(guid: String)
  ToHandle(handle: String, service: Option(String))
}

type RawConfig {
  RawConfig(
    read_scope: String,
    send_scope: String,
    allow_read: Dict(String, String),
    allow_send: Dict(String, String),
    max_messages: Int,
    max_sends_per_hour: Int,
    database_path: Option(String),
    address_book_path: Option(String),
  )
}

const osascript_path = "/usr/bin/osascript"

pub fn declaration() -> settings.Declaration {
  settings.declaration(section())
}

pub fn load() -> Result(Config, String) {
  use raw <- result.try(settings.load_section(section()))
  parse_config(raw)
}

fn section() -> settings.Section(RawConfig) {
  let read_scope =
    settings.text(
      "readScope",
      "read scope",
      "Which chats the model can read: allowlist (default), direct (all 1:1 chats), or all (1:1 and group chats).",
      "allowlist",
    )
  let send_scope =
    settings.text(
      "sendScope",
      "send scope",
      "Who the model can text as you: disabled (default), allowlist, direct (any 1:1 contact), or all (1:1 and existing group chats).",
      "disabled",
    )
  let allow_read =
    settings.map(
      "allowRead",
      "allowed to read",
      "Named contacts or chat GUIDs readable in allowlist mode, e.g. alice -> +15551234567 or family -> any;+;chat123.",
    )
  let allow_send =
    settings.map(
      "allowSend",
      "allowed to send",
      "Named contacts or chat GUIDs the model may send to in allowlist mode, e.g. alice -> +15551234567.",
    )
  let max_messages =
    settings.whole(
      "maxMessages",
      "max messages per read",
      "Maximum messages returned by one read or search call.",
      50,
      1,
      200,
    )
  let max_sends =
    settings.whole(
      "maxSendsPerHour",
      "max sends per hour",
      "Maximum outbound messages allowed per rolling hour.",
      20,
      1,
      200,
    )
  let db_path =
    settings.optional_text(
      "databasePath",
      "chat.db path",
      "Optional override for ~/Library/Messages/chat.db.",
    )
  let ab_path =
    settings.optional_text(
      "addressBookPath",
      "AddressBook path",
      "Optional override for ~/Library/Application Support/AddressBook used to resolve contact names.",
    )
  settings.section(
    "macos-messages",
    "macOS Messages",
    settings.Tools,
    [
      settings.Field(
        "status",
        "status",
        "macOS readiness, Messages database access, and active scope.",
        settings.Info(status_line),
      ),
      settings.field(read_scope),
      settings.field(send_scope),
      settings.field(allow_read),
      settings.field(allow_send),
      settings.field(max_messages),
      settings.field(max_sends),
      settings.field(db_path),
      settings.field(ab_path),
    ],
    {
      use raw_read <- settings.value(read_scope)
      use raw_send <- settings.value(send_scope)
      use raw_allow_read <- settings.value(allow_read)
      use raw_allow_send <- settings.value(allow_send)
      use max_messages <- settings.value(max_messages)
      use max_sends_per_hour <- settings.value(max_sends)
      use database_path <- settings.value(db_path)
      use address_book_path <- settings.value(ab_path)
      decode.success(RawConfig(
        raw_read,
        raw_send,
        raw_allow_read,
        raw_allow_send,
        max_messages,
        max_sends_per_hour,
        database_path,
        address_book_path,
      ))
    },
    fn(raw) { parse_config(raw) |> result.replace(raw) },
  )
}

fn parse_config(raw: RawConfig) -> Result(Config, String) {
  use read_scope <- result.try(parse_read_scope(raw.read_scope))
  use send_scope <- result.try(parse_send_scope(raw.send_scope))
  use allow_read <- result.try(parse_entries("allowRead", raw.allow_read))
  use allow_send <- result.try(parse_entries("allowSend", raw.allow_send))
  Ok(Config(
    read_scope:,
    send_scope:,
    allow_read:,
    allow_send:,
    max_messages: raw.max_messages,
    max_sends_per_hour: raw.max_sends_per_hour,
    database_path: raw.database_path,
    address_book_path: raw.address_book_path,
  ))
}

/// Parses a `readScope` value.
fn parse_read_scope(value: String) -> Result(ReadScope, String) {
  case string.trim(value) {
    "allowlist" -> Ok(ReadAllowlist)
    "direct" -> Ok(ReadDirect)
    "all" -> Ok(ReadAll)
    _ -> Error("readScope must be allowlist, direct, or all")
  }
}

/// Parses a `sendScope` value.
fn parse_send_scope(value: String) -> Result(SendScope, String) {
  case string.trim(value) {
    "disabled" -> Ok(SendDisabled)
    "allowlist" -> Ok(SendAllowlist)
    "direct" -> Ok(SendDirect)
    "all" -> Ok(SendAll)
    _ -> Error("sendScope must be disabled, allowlist, direct, or all")
  }
}

pub fn read_scope_name(scope: ReadScope) -> String {
  case scope {
    ReadAllowlist -> "allowlist"
    ReadDirect -> "direct"
    ReadAll -> "all"
  }
}

pub fn send_scope_name(scope: SendScope) -> String {
  case scope {
    SendDisabled -> "disabled"
    SendAllowlist -> "allowlist"
    SendDirect -> "direct"
    SendAll -> "all"
  }
}

fn parse_entries(
  field: String,
  entries: Dict(String, String),
) -> Result(Dict(String, Target), String) {
  dict.to_list(entries)
  |> list.try_map(fn(entry) {
    let #(alias, raw) = entry
    target.parse(raw)
    |> result.map(fn(parsed) { #(alias, parsed) })
    |> result.map_error(fn(reason) { field <> "." <> alias <> ": " <> reason })
  })
  |> result.map(dict.from_list)
}

/// Resolves the `chat.db` path from settings or `$HOME/Library/Messages/chat.db`.
pub fn effective_database_path(cfg: Config) -> Result(String, String) {
  case cfg.database_path {
    Some(path) -> Ok(path)
    None ->
      case albedo_env.lookup("HOME") {
        Some(home) if home != "" ->
          Ok(albedo_file.join(home, "Library/Messages/chat.db"))
        _ -> Error("HOME is not set; configure macos-messages.databasePath")
      }
  }
}

/// Resolves the Apple Contacts AddressBook directory, or `None` when a custom
/// `databasePath` is configured without an explicit `addressBookPath`.
pub fn effective_address_book_path(cfg: Config) -> Option(String) {
  case cfg.address_book_path, cfg.database_path {
    Some(path), _ -> Some(path)
    None, Some(_) -> None
    None, None ->
      case albedo_env.lookup("HOME") {
        Some(home) if home != "" ->
          Some(albedo_file.join(home, "Library/Application Support/AddressBook"))
        _ -> None
      }
  }
}

/// Whether Contacts lookup is unrestricted (`direct` or `all` read/send scope)
/// or restricted to direct handles listed in `allowRead`/`allowSend`.
pub fn contact_scope_open(cfg: Config) -> Bool {
  cfg.read_scope != ReadAllowlist
  || cfg.send_scope == SendDirect
  || cfg.send_scope == SendAll
}

/// Whether `cfg` allows surfacing a contact handle in `messages.contacts()`.
pub fn handle_in_contact_scope(cfg: Config, handle: String) -> Bool {
  use <- bool.guard(contact_scope_open(cfg), True)
  matches_any(cfg.allow_read, "", handle, False)
  || matches_any(cfg.allow_send, "", handle, False)
}

/// Whether `cfg` allows reading a chat with `guid`, `identifier`, and `is_group`.
pub fn chat_readable(
  cfg: Config,
  guid: String,
  identifier: String,
  is_group: Bool,
) -> Bool {
  case cfg.read_scope {
    ReadAll -> True
    ReadDirect ->
      !is_group || matches_any(cfg.allow_read, guid, identifier, is_group)
    ReadAllowlist -> matches_any(cfg.allow_read, guid, identifier, is_group)
  }
}

/// Finds a configured alias matching a chat, checking `allow_read` then `allow_send`.
pub fn alias_for_chat(
  cfg: Config,
  guid: String,
  identifier: String,
  is_group: Bool,
) -> Option(String) {
  find_alias(cfg.allow_read, guid, identifier, is_group)
  |> option.lazy_or(fn() {
    find_alias(cfg.allow_send, guid, identifier, is_group)
  })
}

/// Resolves and authorizes a read/search chat reference against `cfg`.
pub fn resolve_read_target(
  cfg: Config,
  raw: String,
) -> Result(ReadTarget, String) {
  let trimmed = string.trim(raw)
  use <- bool.guard(trimmed == "", Error("chat reference cannot be blank"))
  case dict.get(cfg.allow_read, trimmed) {
    Ok(allowed) -> Ok(target_to_read(allowed))
    Error(_) -> {
      use parsed <- result.try(target.parse(trimmed))
      case target_readable(cfg, parsed) {
        True -> Ok(target_to_read(parsed))
        False ->
          Error(
            "chat is outside the configured macos-messages readScope ("
            <> read_scope_name(cfg.read_scope)
            <> ")",
          )
      }
    }
  }
}

/// Resolves and authorizes an outbound message destination against `cfg`.
pub fn resolve_send_target(
  cfg: Config,
  raw: String,
  service: Option(String),
) -> Result(SendDestination, String) {
  use <- bool.guard(
    cfg.send_scope == SendDisabled,
    Error(
      "sending messages is disabled; set macos-messages.sendScope to allowlist, direct, or all",
    ),
  )
  let trimmed = string.trim(raw)
  use <- bool.guard(trimmed == "", Error("recipient cannot be blank"))
  use validated_service <- result.try(validate_service(service))
  use resolved <- result.try(case dict.get(cfg.allow_send, trimmed) {
    Ok(allowed) -> Ok(allowed)
    Error(_) -> {
      use parsed <- result.try(target.parse(trimmed))
      case target_sendable(cfg, parsed) {
        True -> Ok(parsed)
        False ->
          Error(
            "recipient is outside the configured macos-messages sendScope ("
            <> send_scope_name(cfg.send_scope)
            <> ")",
          )
      }
    }
  })
  target_to_send(resolved, validated_service)
}

fn validate_service(service: Option(String)) -> Result(Option(String), String) {
  case service {
    None -> Ok(None)
    Some("iMessage") -> Ok(Some("iMessage"))
    Some("SMS") -> Ok(Some("SMS"))
    Some("RCS") -> Ok(Some("RCS"))
    Some(_) -> Error("service must be \"iMessage\", \"SMS\", or \"RCS\"")
  }
}

fn target_to_read(value: Target) -> ReadTarget {
  case value {
    target.ChatGuid(guid, _) -> ByChatGuid(guid)
    target.DirectHandle(normalized, _) -> ByHandle(normalized)
    target.GroupChatId(identifier) -> ByGroupId(identifier)
  }
}

fn target_to_send(
  value: Target,
  service: Option(String),
) -> Result(SendDestination, String) {
  case value {
    target.ChatGuid(guid, True) -> Ok(ToChat(guid))
    target.ChatGuid(guid, False) -> Ok(direct_chat_to_send(guid, service))
    target.DirectHandle(normalized, _) -> Ok(ToHandle(normalized, service))
    target.GroupChatId(_) ->
      Error(
        "sending to a group chat requires its full chat GUID (e.g. any;+;chat... or iMessage;+;chat...)",
      )
  }
}

fn direct_chat_to_send(
  guid: String,
  service: Option(String),
) -> SendDestination {
  case string.split_once(guid, ";-;") {
    Ok(#(prefix, handle)) -> {
      let chosen = case service {
        Some(explicit) -> Some(explicit)
        None -> service_from_guid_prefix(prefix)
      }
      ToHandle(handle, chosen)
    }
    Error(_) -> ToChat(guid)
  }
}

fn service_from_guid_prefix(prefix: String) -> Option(String) {
  case prefix {
    "iMessage" -> Some("iMessage")
    "SMS" -> Some("SMS")
    "RCS" -> Some("RCS")
    _ -> None
  }
}

fn target_readable(cfg: Config, candidate: Target) -> Bool {
  case cfg.read_scope {
    ReadAll -> True
    ReadDirect ->
      case candidate {
        target.DirectHandle(..) | target.ChatGuid(_, False) -> True
        target.ChatGuid(guid, True) ->
          matches_any(cfg.allow_read, guid, "", True)
        target.GroupChatId(id) -> matches_any(cfg.allow_read, "", id, True)
      }
    ReadAllowlist -> target_in_allowlist(cfg.allow_read, candidate)
  }
}

fn target_sendable(cfg: Config, candidate: Target) -> Bool {
  case cfg.send_scope {
    SendDisabled -> False
    SendAll -> True
    SendDirect ->
      case candidate {
        target.DirectHandle(..) | target.ChatGuid(_, False) -> True
        target.ChatGuid(_, True) | target.GroupChatId(_) -> False
      }
    SendAllowlist -> target_in_allowlist(cfg.allow_send, candidate)
  }
}

fn target_in_allowlist(allow: Dict(String, Target), candidate: Target) -> Bool {
  dict.values(allow)
  |> list.any(fn(allowed) {
    case candidate {
      target.ChatGuid(guid, is_group) ->
        target.matches_chat(allowed, guid, guid_identifier(guid), is_group)
      target.DirectHandle(normalized, _) ->
        target.matches_chat(allowed, "", normalized, False)
      target.GroupChatId(identifier) ->
        target.matches_chat(allowed, "", identifier, True)
    }
  })
}

fn guid_identifier(guid: String) -> String {
  case string.split_once(guid, ";-;") {
    Ok(#(_, identifier)) -> identifier
    Error(_) ->
      case string.split_once(guid, ";+;") {
        Ok(#(_, identifier)) -> identifier
        Error(_) -> ""
      }
  }
}

fn matches_any(
  allow: Dict(String, Target),
  guid: String,
  identifier: String,
  is_group: Bool,
) -> Bool {
  dict.values(allow)
  |> list.any(target.matches_chat(_, guid, identifier, is_group))
}

fn find_alias(
  allow: Dict(String, Target),
  guid: String,
  identifier: String,
  is_group: Bool,
) -> Option(String) {
  dict.to_list(allow)
  |> list.find(fn(entry) {
    target.matches_chat(entry.1, guid, identifier, is_group)
  })
  |> result.map(fn(entry) { entry.0 })
  |> option.from_result
}

/// Live summary shown in the read-only `status` settings row.
fn status_line() -> String {
  case load() {
    Error(reason) -> "invalid configuration: " <> reason
    Ok(cfg) -> {
      let db_state = database_status(cfg)
      let read_state =
        scope_label("read", read_scope_name(cfg.read_scope), cfg.allow_read)
      let send_state =
        scope_label("send", send_scope_name(cfg.send_scope), cfg.allow_send)
      let osascript = case info.read(osascript_path) {
        Ok(found) if found.kind == info.Regular -> ""
        _ -> " · osascript missing"
      }
      db_state <> " · " <> read_state <> " · " <> send_state <> osascript
    }
  }
}

fn database_status(cfg: Config) -> String {
  case effective_database_path(cfg) {
    Error(_) -> "chat.db path unavailable"
    Ok(path) ->
      case info.read(path) {
        Error(info.Missing) -> "chat.db missing"
        Error(info.Unreadable(_)) -> "Full Disk Access required"
        Ok(found) if found.kind == info.Regular ->
          case albedo_file.read_prefix(path, 16) {
            Ok(_) -> "chat.db readable"
            Error(_) -> "Full Disk Access required"
          }
        Ok(_) -> "chat.db is not a regular file"
      }
  }
}

fn scope_label(
  kind: String,
  mode: String,
  allow: Dict(String, Target),
) -> String {
  case mode {
    "allowlist" ->
      kind <> ": allowlist (" <> int.to_string(dict.size(allow)) <> ")"
    _ -> kind <> ": " <> mode
  }
}
