//// Asks the pairing helper's own URL parser about a relay before the daemon
//// saves it. `pairing.relay_origin` checks the daemon's policy, but only the
//// helper's parser knows every host it refuses, such as a malformed
//// internationalized name. A saved relay the helper refuses would stop
//// pairing until someone changed it.

import albedo/lifecycle/pairing
import albedo_env
import albedo_ports
import gleam/bit_array
import gleam/string

/// The status `albedo-iroh relay` exits with when its parser refuses the
/// relay. Any other failure exits with another status.
const refused_status = 65

const check_ms = 5000

pub type Problem {
  /// The helper's parser refuses the relay.
  Refused
  /// The helper is not installed, or could not answer.
  Unavailable
}

/// `ALBEDO_IROH_RELAY`, the relay used when none is saved, or empty.
pub fn environment() -> String {
  albedo_env.get("ALBEDO_IROH_RELAY")
}

/// The pairing helper: `ALBEDO_IROH_BIN`, or `albedo-iroh` on the path.
pub fn executable() -> Result(String, Nil) {
  let binary = case albedo_env.get("ALBEDO_IROH_BIN") {
    "" -> "albedo-iroh"
    path -> path
  }
  albedo_ports.find_executable(binary)
}

/// `relay` as the helper writes it, when the helper accepts it and the
/// result is still an origin `pairing.relay_origin` accepts unchanged.
pub fn check(relay: String) -> Result(String, Problem) {
  case executable() {
    Error(Nil) -> Error(Unavailable)
    Ok(binary) ->
      case
        albedo_ports.start(binary, [
          albedo_ports.Args(["relay", relay]),
          albedo_ports.Binary,
          albedo_ports.ExitStatus,
          albedo_ports.StderrToStdout,
          albedo_ports.Hide,
        ])
      {
        Error(_) -> Error(Unavailable)
        Ok(port) ->
          case albedo_ports.collect(port, check_ms) {
            Ok(#(0, output)) -> canonical(output)
            Ok(#(status, _)) if status == refused_status -> Error(Refused)
            _ -> Error(Unavailable)
          }
      }
  }
}

fn canonical(output: BitArray) -> Result(String, Problem) {
  case bit_array.to_string(output) {
    Ok(text) -> {
      let relay = string.trim_end(text)
      case pairing.relay_origin(relay) {
        Ok(origin) if origin == relay -> Ok(relay)
        _ -> Error(Refused)
      }
    }
    Error(Nil) -> Error(Unavailable)
  }
}
