//// Parsing, normalization, and matching for macOS Messages handles and chat IDs.

import gleam/bool
import gleam/list
import gleam/string

/// A validated target in an allowlist or tool argument.
pub type Target {
  /// A direct 1:1 handle: normalized phone number or lowercased email.
  DirectHandle(normalized: String, raw: String)
  /// A specific Apple Messages chat GUID (`any;-;...`, `any;+;...`,
  /// `iMessage;-;...`, or `iMessage;+;...`).
  ChatGuid(guid: String, is_group: Bool)
  /// A group chat identifier (`chat<digits>` or 32-char hex identifier).
  GroupChatId(identifier: String)
}

/// Parses a phone number, email address, chat GUID, or group chat identifier.
pub fn parse(raw: String) -> Result(Target, String) {
  let trimmed = string.trim(raw)
  use <- bool.guard(trimmed == "", Error("target cannot be blank"))
  case is_chat_guid(trimmed), is_group_identifier(trimmed) {
    True, _ -> parse_chat_guid(trimmed)
    False, True -> Ok(GroupChatId(trimmed))
    False, False -> parse_handle(trimmed)
  }
}

/// Whether two direct handles name the same email or phone number.
fn handles_match(left: String, right: String) -> Bool {
  let left = normalize_handle(left)
  let right = normalize_handle(right)
  case left == right {
    True -> True
    False ->
      case string.contains(left, "@") || string.contains(right, "@") {
        True -> False
        False -> same_phone_digits(strip_plus(left), strip_plus(right))
      }
  }
}

fn same_phone_digits(left: String, right: String) -> Bool {
  use <- bool.guard(left == right, True)
  is_nanp_pair(left, right) || is_nanp_pair(right, left)
}

fn is_nanp_pair(with_country: String, local: String) -> Bool {
  case with_country {
    "1" <> tail -> string.code_unit_size(tail) == 10 && tail == local
    _ -> False
  }
}

/// Normalizes a phone number or email handle for comparison.
fn normalize_handle(raw: String) -> String {
  let trimmed = string.trim(raw)
  case string.contains(trimmed, "@") {
    True -> string.lowercase(trimmed)
    False -> normalize_phone(trimmed)
  }
}

/// Whether `target` authorizes access to a chat with `guid`, `identifier`,
/// and `is_group`. Direct handles only match 1:1 chats, never group chats.
pub fn matches_chat(
  target: Target,
  guid: String,
  identifier: String,
  is_group: Bool,
) -> Bool {
  case target {
    ChatGuid(expected, _) -> guid == expected
    GroupChatId(expected) -> is_group && identifier == expected
    DirectHandle(normalized, _) ->
      !is_group && handles_match(identifier, normalized)
  }
}

fn is_chat_guid(value: String) -> Bool {
  string.contains(value, ";-;") || string.contains(value, ";+;")
}

fn parse_chat_guid(guid: String) -> Result(Target, String) {
  let is_group = string.contains(guid, ";+;")
  let separator = case is_group {
    True -> ";+;"
    False -> ";-;"
  }
  case string.split_once(guid, separator) {
    Ok(#(service, rest)) if service != "" && rest != "" ->
      Ok(ChatGuid(guid:, is_group:))
    _ -> Error("invalid chat GUID: " <> guid)
  }
}

fn is_group_identifier(value: String) -> Bool {
  case value {
    "chat" <> rest if rest != "" -> all_digits(rest)
    _ -> is_hex_group_id(value)
  }
}

fn is_hex_group_id(value: String) -> Bool {
  let codes = codepoints(value)
  list.length(codes) == 32 && list.all(codes, is_hex_char)
}

fn parse_handle(value: String) -> Result(Target, String) {
  case string.contains(value, "@") {
    True -> parse_email(value)
    False -> parse_phone(value)
  }
}

fn parse_email(value: String) -> Result(Target, String) {
  case string.split(value, "@") {
    [local, domain] if local != "" && domain != "" ->
      case string.contains(domain, ".") {
        True ->
          Ok(DirectHandle(normalized: string.lowercase(value), raw: value))
        False -> Error("invalid email handle: " <> value)
      }
    _ -> Error("invalid email handle: " <> value)
  }
}

fn parse_phone(value: String) -> Result(Target, String) {
  let codes = codepoints(value)
  use <- bool.guard(
    !list.all(codes, is_phone_char),
    Error("invalid phone or chat target: " <> value),
  )
  let digits = list.filter(codes, is_digit)
  let count = list.length(digits)
  case count >= 5 && count <= 15 {
    True -> Ok(DirectHandle(normalized: normalize_phone(value), raw: value))
    False -> Error("phone number must contain 5 to 15 digits: " <> value)
  }
}

fn normalize_phone(value: String) -> String {
  let has_plus = string.starts_with(value, "+")
  let digits =
    value
    |> string.to_utf_codepoints
    |> list.filter(fn(cp) { is_digit(string.utf_codepoint_to_int(cp)) })
    |> string.from_utf_codepoints
  case has_plus, digits {
    True, "" -> string.lowercase(value)
    True, _ -> "+" <> digits
    False, "" -> string.lowercase(value)
    False, _ -> digits
  }
}

fn strip_plus(value: String) -> String {
  case value {
    "+" <> rest -> rest
    _ -> value
  }
}

fn all_digits(value: String) -> Bool {
  let codes = codepoints(value)
  codes != [] && list.all(codes, is_digit)
}

fn codepoints(value: String) -> List(Int) {
  value
  |> string.to_utf_codepoints
  |> list.map(string.utf_codepoint_to_int)
}

fn is_digit(code: Int) -> Bool {
  code >= 48 && code <= 57
}

fn is_hex_char(code: Int) -> Bool {
  is_digit(code)
  || { code >= 65 && code <= 70 }
  || { code >= 97 && code <= 102 }
}

fn is_phone_char(code: Int) -> Bool {
  is_digit(code)
  || code == 43
  || code == 45
  || code == 32
  || code == 40
  || code == 41
  || code == 46
}
