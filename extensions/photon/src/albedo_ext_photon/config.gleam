//// The Spectrum setup command atomically publishes the pairing in Albedo's
//// home. Only absent configuration falls back to the legacy server pairing.

import albedo_env
import albedo_ext_photon/ledger.{type Pair, Pair}
import albedo_file
import albedo_file/info
import albedo_sdk/settings
import albedo_sdk/settings_store
import gleam/bit_array
import gleam/bool
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const max_project_bytes = 65_536

/// A validated pairing together with its helper environment and secret
/// fingerprint, so callers detect credential rotations without exposing secrets.
pub opaque type Loaded {
  Loaded(
    pair: Pair,
    environment: List(#(String, String)),
    secret: String,
    assigned: Option(String),
  )
}

type Pairing {
  Pairing(pair: Pair, assigned: Option(String), secret: String)
}

fn section() -> settings.Section(String) {
  let style =
    settings.text(
      "replyStyle",
      "automatic replies",
      "Use message for a regular iMessage or thread to reply under the incoming text.",
      "message",
    )
  settings.section(
    "photon",
    "Photon",
    settings.Tools,
    [
      settings.Field(
        "pairing",
        "pairing",
        "Use albedo photon setup --phone NUMBER on the daemon host to pair a line. Check the connection with albedo photon status.",
        settings.Info(fn() {
          case pairing() {
            None -> "unpaired"
            Some(entry) -> {
              let numbers = case entry.assigned {
                Some(number) -> entry.pair.recipient <> " → " <> number
                None -> entry.pair.recipient
              }
              numbers <> " · session " <> entry.pair.session
            }
          }
        }),
      ),
      settings.field(style),
    ],
    {
      use value <- settings.value(style)
      decode.success(value)
    },
    fn(value) {
      case value {
        "message" | "thread" -> Ok(value)
        _ -> Error("automatic replies must be message or thread")
      }
    },
  )
}

pub fn declaration() -> settings.Declaration {
  settings.declaration(section())
}

pub fn threaded_answers() -> Bool {
  settings.load_section(section()) == Ok("thread")
}

pub fn project_file() -> String {
  albedo_file.join(settings.home(), "photon.json")
}

pub fn pair() -> Option(Pair) {
  option.map(pairing(), fn(entry) { entry.pair })
}

pub fn load() -> Option(Loaded) {
  use entry <- option.map(pairing())
  Loaded(
    pair: entry.pair,
    environment: environment(entry.pair),
    secret: entry.secret,
    assigned: entry.assigned,
  )
}

pub fn loaded_pair(loaded: Loaded) -> Pair {
  loaded.pair
}

pub fn loaded_environment(loaded: Loaded) -> List(#(String, String)) {
  loaded.environment
}

@internal
pub fn loaded_for_test(
  pair: Pair,
  environment: List(#(String, String)),
  secret: String,
) -> Loaded {
  Loaded(pair:, environment:, secret:, assigned: None)
}

fn pairing() -> Option(Pairing) {
  let home = settings.home()
  settings_store.lock(home, fn() { read_pairing(home) }, fn(_) { None })
}

fn read_pairing(home: String) -> Option(Pairing) {
  let path = albedo_file.join(home, "photon.json")
  case info.read_link(path) {
    Error(info.Missing) ->
      validated(Pair(
        albedo_env.get("ALBEDO_PHOTON_SESSION_ID"),
        albedo_env.get("ALBEDO_PHOTON_ADDRESS"),
        albedo_env.get("ALBEDO_PHOTON_RECIPIENT"),
      ))
      |> option.map(fn(pair) { Pairing(pair, None, "") })
    Error(info.Unreadable(_)) -> None
    Ok(found) ->
      case
        found.kind == info.Regular
        && found.size <= max_project_bytes
        && int.bitwise_and(found.mode, 0o077) == 0
      {
        False -> None
        True ->
          case albedo_file.read_prefix(path, max_project_bytes + 1) {
            Ok(bytes) ->
              case bit_array.byte_size(bytes) <= max_project_bytes {
                True -> decode_pairing(bytes)
                False -> None
              }
            Error(_) -> None
          }
      }
  }
}

fn decode_pairing(bytes: BitArray) -> Option(Pairing) {
  let decoded = {
    use raw <- result.try(bit_array.to_string(bytes))
    json.parse(raw, {
      use project <- decode.field("projectId", decode.string)
      use secret <- decode.field("projectSecret", decode.string)
      use session <- decode.field("session", decode.string)
      use recipient <- decode.field("recipient", decode.string)
      use assigned <- decode.field(
        "assignedNumber",
        decode.optional(decode.string),
      )
      decode.success(#(project, secret, session, recipient, assigned))
    })
    |> result.replace_error(Nil)
  }
  // The helper reads the same file and refuses a pairing that the daemon
  // accepted here. Reject it first so a malformed file cannot put the
  // manager in a loop that starts a helper which is certain to exit.
  case decoded {
    Ok(#(project, secret, session, recipient, assigned)) ->
      case
        project != ""
        && secret != ""
        && session != ""
        && e164(recipient)
        && valid_assigned(assigned)
      {
        True ->
          Some(Pairing(
            Pair(session, "spectrum:" <> project, recipient),
            assigned,
            secret,
          ))
        False -> None
      }
    _ -> None
  }
}

fn validated(pair: Pair) -> Option(Pair) {
  use <- bool.guard(
    when: pair.session == "" || pair.server == "" || pair.recipient == "",
    return: None,
  )
  Some(pair)
}

// The same international number the helper's `readPairing` accepts.
fn e164(value: String) -> Bool {
  let codepoints =
    list.map(string.to_utf_codepoints(value), string.utf_codepoint_to_int)
  case codepoints {
    [43, first, ..rest] if first >= 49 && first <= 57 ->
      list.length(rest) >= 7
      && list.length(rest) <= 14
      && list.all(rest, is_digit)
    _ -> False
  }
}

fn is_digit(code: Int) -> Bool {
  code >= 48 && code <= 57
}

fn valid_assigned(assigned: Option(String)) -> Bool {
  case assigned {
    None -> True
    Some(value) -> e164(value)
  }
}

pub fn environment(pair: Pair) -> List(#(String, String)) {
  let auth = case string.split_once(pair.server, ":") {
    Ok(#("spectrum", project)) -> [
      #("PHOTON_PROJECT_FILE", project_file()),
      #("PHOTON_PROJECT_ID", project),
    ]
    _ -> [
      #("PHOTON_PROJECT_FILE", ""),
      #("PHOTON_ADDRESS", pair.server),
      #("PHOTON_TOKEN", albedo_env.get("PHOTON_TOKEN")),
      #("ALBEDO_PHOTON_TOKEN_FILE", albedo_env.get("ALBEDO_PHOTON_TOKEN_FILE")),
    ]
  }
  [#("PHOTON_RECIPIENT", pair.recipient), ..auth]
}
