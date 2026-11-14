//// Each MCP server's saved secrets. They never enter extension settings,
//// prompt context, or API responses. They live in the `mcp` section of
//// creds.json. A missing file means no saved secrets, and a file others can
//// read is an error.

import albedo/harness/sdk/file_status
import albedo/harness/sdk/settings
import albedo/harness/sdk/settings_documents
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/int

const max_bytes = 1_048_576

/// `name`'s secrets in this daemon's home.
pub fn server(name: String) -> Result(Dynamic, String) {
  server_at(settings.home(), name)
}

/// `name`'s secrets in `home`: an empty object when it has none.
pub fn server_at(home: String, name: String) -> Result(Dynamic, String) {
  case file_status.link_status(file_status.join(home, "creds.json")) {
    Error(file_status.Missing) -> Ok(empty())
    Ok(file_status.Status(file_status.Regular, size, mode))
      if size <= max_bytes
    ->
      case int.bitwise_and(mode, 0o077) {
        0 -> saved(home, name)
        _ -> Error(unsafe_file)
      }
    _ -> Error(unsafe_file)
  }
}

const unsafe_file = "creds.json must be a regular 0600 file under ~/.albedo"

fn saved(home: String, name: String) -> Result(Dynamic, String) {
  case settings_documents.mcp_secrets(home) {
    Ok(servers) ->
      case dict.get(servers, name) {
        Ok(secrets) -> Ok(secrets)
        Error(Nil) -> Ok(empty())
      }
    Error(reason) ->
      case reason == atom.to_dynamic(atom.create("enoent")) {
        True -> Ok(empty())
        False -> Error("invalid creds.json")
      }
  }
}

fn empty() -> Dynamic {
  dynamic.properties([])
}
