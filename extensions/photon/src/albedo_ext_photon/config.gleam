//// The Spectrum setup command atomically publishes the pairing in Albedo's
//// home. Only absent configuration falls back to the legacy server pairing.

import albedo_env
import albedo_ext_photon/ledger.{type Pair, Pair}
import albedo_file
import albedo_sdk/settings
import gleam/bit_array
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub fn project_file() -> String {
  albedo_file.join(settings.home(), "photon.json")
}

pub fn pair() -> Option(Pair) {
  case albedo_file.read_optional(project_file()) {
    Ok(None) ->
      validated(Pair(
        albedo_env.get("ALBEDO_PHOTON_SESSION_ID"),
        albedo_env.get("ALBEDO_PHOTON_ADDRESS"),
        albedo_env.get("ALBEDO_PHOTON_RECIPIENT"),
      ))
    Ok(Some(bytes)) -> {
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
            True -> Some(Pair(session, "spectrum:" <> project, recipient))
            False -> None
          }
        _ -> None
      }
    }
    Error(_) -> None
  }
}

fn validated(pair: Pair) -> Option(Pair) {
  case pair.session != "" && pair.server != "" && pair.recipient != "" {
    True -> Some(pair)
    False -> None
  }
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
