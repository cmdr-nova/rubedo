//// The Spectrum setup command atomically publishes the pairing in Albedo's
//// home. Only absent configuration falls back to the legacy server pairing.

import albedo_env
import albedo_ext_photon/ledger.{type Pair, Pair}
import albedo_file
import albedo_sdk/settings
import gleam/bit_array
import gleam/dynamic/decode
import gleam/json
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
          use session <- decode.field("session", decode.string)
          use recipient <- decode.field("recipient", decode.string)
          decode.success(Pair(session, "spectrum:" <> project, recipient))
        })
        |> result.replace_error(Nil)
      }
      case decoded {
        Ok(pair) if pair.server != "spectrum:" -> validated(pair)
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
