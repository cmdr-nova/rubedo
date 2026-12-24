//// Process-owned model tool restriction. Session configuration and model
//// selection cannot relax a daemon started with this restriction.

import albedo_env
import albedo_file
import albedo_file/info
import albedo_sdk/chat_mode
import gleam/bit_array
import gleam/http.{type Method, Delete, Get, Post, Put}
import gleam/option
import gleam/result

/// Presence is intentional: even an empty or misspelled value denies tools.
/// Leave the variable unset for the normal model-facts behavior.
pub fn model_tools_off(endpoint: String, model: String) -> Bool {
  restricted_home()
  || option.is_some(albedo_env.lookup("RUBEDO_MODEL_TOOLS_OFF"))
  || chat_mode.tools_off(endpoint, model)
}

const seal_name = "rubedo-restricted-home"

const seal_value = "rubedo-restricted-home-v1"

/// A separate, dedicated home is sealed before opening its session database.
/// The caller holds the daemon home lock. Existing homes cannot be converted
/// in place: a failed initialisation must not leave a half-restricted daemon.
pub fn bind_home(home: String, initialize: Bool) -> Result(Bool, String) {
  let path = albedo_file.join(home, seal_name)
  let bytes = <<seal_value:utf8>>
  case info.read_link(path) {
    Ok(info.Info(kind: info.Regular, size:, ..)) ->
      case
        size == bit_array.byte_size(bytes)
        && albedo_file.read(path) == Ok(bytes)
      {
        True ->
          albedo_file.sync_parent(path)
          |> result.replace_error("restricted home seal is not durable")
          |> result.replace(True)
        False -> Error("restricted home seal is invalid")
      }
    Ok(_) -> Error("restricted home seal is invalid")
    Error(info.Missing) ->
      case initialize {
        False -> Ok(False)
        True ->
          case info.read_link(albedo_file.join(home, "albedo.sqlite")) {
            Error(info.Missing) ->
              albedo_file.write_private_durable(path, bytes)
              |> result.replace_error("could not persist restricted home seal")
              |> result.replace(True)
            _ ->
              Error("restricted home must be initialized before storage exists")
          }
      }
    Error(_) -> Error("could not inspect restricted home seal")
  }
}

/// Set once at startup, before any session is recovered or listener opened.
/// The marker, rather than a session or model setting, restores it on restart.
pub fn restricted_home() -> Bool {
  option.is_some(albedo_env.lookup("RUBEDO_RESTRICTED_HOME_ACTIVE"))
}

/// The trusted local broker gets only the narrow native text-session surface.
/// No ACP, commands, transfers, extension services, auth changes or file access.
pub fn native_route(method: Method, path: List(String)) -> Bool {
  case method, path {
    Get, ["server"]
    | Get, ["sessions"]
    | Get, ["events"]
    | Get, ["sessions", _]
    | Get, ["sessions", _, "configuration"]
    | Get, ["sessions", _, "status"]
    | Get, ["sessions", _, "history"]
    | Get, ["sessions", _, "inputs", _]
    | Put, ["sessions", _]
    | Put, ["sessions", _, "inputs", _]
    | Post, ["sessions", _, "inputs", _, "cancel"]
    | Post, ["sessions", _, "interrupt"]
    | Delete, ["sessions", _]
    | Post, ["server", "shutdown"]
    -> True
    _, _ -> False
  }
}
