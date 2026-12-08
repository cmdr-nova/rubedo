//// Per-profile headers on the generic OpenAI extension: config decoding and
//// validation (valid tokens, reserved names, CR/LF, unknown placeholders),
//// per-request `{session_id}` and `{session_name}` substitution, rename
//// tracking, empty names, and injection sanitisation.

import albedo_ext_openai/extension
import albedo_ext_openai/headers
import gleam/dict
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string

pub fn config_decoder_reads_valid_headers_and_defaults_missing_test() -> Nil {
  let raw =
    "{\"imageEdge\":1024,\"headers\":{\"x-gateway-session-id\":\"{session_id}\",\"x-gateway-tags\":\"albedo,{session_name}\"}}"
  let assert Ok(config) = json.parse(raw, extension.config_decoder())
  assert config.image_edge == 1024
  let assert Ok(parsed) = headers.validate(config.headers)
  assert headers.expand(parsed, "sess-1", "my work")
    == [
      #("x-gateway-session-id", "sess-1"),
      #("x-gateway-tags", "albedo,my work"),
    ]

  // Missing or null `headers` decodes to an empty dict.
  let assert Ok(missing) = json.parse("{}", extension.config_decoder())
  assert missing.headers == dict.new()
  let assert Ok(nullable) =
    json.parse("{\"headers\":null}", extension.config_decoder())
  assert nullable.headers == dict.new()
}

pub fn validate_rejects_unknown_placeholder_and_names_it_test() -> Nil {
  let assert Error(reason) =
    headers.validate(dict.from_list([#("x-custom", "pre-{unknown}-post")]))
  assert string.contains(reason, "{unknown}")

  let assert Error(unclosed) =
    headers.validate(dict.from_list([#("x-custom", "pre-{session_id")]))
  assert string.contains(unclosed, "{session_id")
}

pub fn validate_rejects_reserved_header_names_case_insensitively_test() -> Nil {
  let reserved = [
    "authorization",
    "Authorization",
    "CONTENT-TYPE",
    "Accept",
    "user-agent",
    "User-Agent",
    "session-id",
    "Session-Id",
  ]
  assert list.all(reserved, fn(name) {
    case headers.validate(dict.from_list([#(name, "val")])) {
      Error(_) -> True
      Ok(_) -> False
    }
  })
}

pub fn validate_rejects_invalid_header_tokens_and_case_duplicates_test() -> Nil {
  let assert Error(_) = headers.validate(dict.from_list([#("", "val")]))
  let assert Error(_) =
    headers.validate(dict.from_list([#("bad header", "val")]))
  let assert Error(_) = headers.validate(dict.from_list([#("bad:name", "val")]))
  let assert Error(_) =
    headers.validate(dict.from_list([#("x-foo", "a"), #("X-Foo", "b")]))
  Nil
}

pub fn validate_rejects_crlf_in_literal_header_values_test() -> Nil {
  let assert Error(_) =
    headers.validate(dict.from_list([#("x-gateway-tags", "a\r\nx-evil: 1")]))
  let assert Error(_) =
    headers.validate(dict.from_list([#("x-gateway-tags", "a\nb")]))
  let assert Error(_) =
    headers.validate(dict.from_list([#("x-gateway-tags", "a\rb")]))
  Nil
}

pub fn expand_substitutes_id_name_rename_and_empty_name_test() -> Nil {
  let assert Ok(parsed) =
    headers.validate(
      dict.from_list([
        #("x-gateway-session-id", "{session_id}"),
        #("x-gateway-tags", "albedo,{session_name}"),
        #("x-only-name", "{session_name}"),
      ]),
    )

  // Initial unnamed session: `{session_name}` is `""`; header with only
  // `{session_name}` is omitted because nothing is left.
  let unnamed = headers.session_name("", None, "new session")
  assert unnamed == ""
  assert headers.expand(parsed, "01a23815", unnamed)
    == [
      #("x-gateway-session-id", "01a23815"),
      #("x-gateway-tags", "albedo,"),
    ]

  // After rename, expanding the same validated headers picks up the new name.
  let renamed = headers.session_name("fix upload tests", None, "new session")
  assert renamed == "fix upload tests"
  assert headers.expand(parsed, "01a23815", renamed)
    == [
      #("x-gateway-session-id", "01a23815"),
      #("x-gateway-tags", "albedo,fix upload tests"),
      #("x-only-name", "fix upload tests"),
    ]

  // Child agent uses its family name when no user-given name is set.
  assert headers.session_name("", Some("scout"), "new session") == "scout"
  // Model-chosen title is used when neither given nor family name is set.
  assert headers.session_name("", None, "investigate cache")
    == "investigate cache"
}

pub fn expand_drops_injection_and_control_characters_or_omits_empty_test() -> Nil {
  let assert Ok(parsed) =
    headers.validate(
      dict.from_list([
        #("x-gateway-tags", "albedo,{session_name}"),
        #("x-name-only", "{session_name}"),
        #("x-session", "{session_id}"),
      ]),
    )

  // CR, LF, NUL, tab, ESC, DEL, and non-ASCII are stripped from substituted values.
  assert headers.expand(
      parsed,
      "id\r\nx-injected: 1",
      "work\r\nx-evil: 2\u{0000}\t\u{001b}\u{007f}é!",
    )
    == [
      #("x-gateway-tags", "albedo,workx-evil: 2!"),
      #("x-name-only", "workx-evil: 2!"),
      #("x-session", "idx-injected: 1"),
    ]

  // When a substituted value consists solely of dropped characters, nothing
  // remains after sanitising, so the header is omitted.
  assert headers.expand(parsed, "sess-1", "\r\n\t\u{0000}\u{007f}🚀")
    == [
      #("x-gateway-tags", "albedo,"),
      #("x-session", "sess-1"),
    ]
}
