//// The saved channel settings: which configured servers sessions may listen
//// to (`channel: true`), and the quiet window an event waits.

import albedo_ext_mcp/secrets
import albedo_ext_mcp/servers
import albedo_sdk/settings
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/list
import gleam/option.{Some}
import gleam/result
import gleam/string

/// The quiet window an event waits when the settings name none.
pub const default_debounce_ms = 1500

/// The longest quiet window the settings accept.
pub const max_debounce_ms = 7000

/// One configured server whose saved settings turn its channel on.
pub type Server {
  Server(
    name: String,
    definition: Dynamic,
    secret: Dynamic,
    fingerprint: String,
  )
}

/// The channel servers in name order, the quiet window, and the servers that
/// turn their channel on but cannot be opened as saved, with why.
pub type Config {
  Config(
    servers: List(Server),
    debounce_ms: Int,
    refused: List(#(String, String)),
  )
}

/// The `channelDebounceMs` setting, so `/config` shows it and a save refuses
/// a value out of range.
pub fn debounce() -> settings.Setting(Int) {
  settings.whole(
    "channelDebounceMs",
    "Channel quiet window",
    "Milliseconds an MCP channel event waits for a quiet window before it joins a turn; 0 posts each event as it arrives.",
    default_debounce_ms,
    0,
    max_debounce_ms,
  )
}

/// The channel settings as saved. One server's unusable settings never stop
/// the others, and a quiet window out of range is the default.
pub fn read() -> Result(Config, String) {
  use section <- result.try(settings.read_extension_section(
    settings.home(),
    "mcp",
  ))
  use definitions <- result.try(case dict.get(section, "servers") {
    Error(Nil) -> Ok(dict.new())
    Ok(value) ->
      decode.run(value, decode.dict(decode.string, decode.dynamic))
      |> result.replace_error("invalid MCP server definitions")
  })
  let debounce_ms = case
    dict.get(section, "channelDebounceMs")
    |> result.try(fn(value) {
      decode.run(value, decode.int) |> result.replace_error(Nil)
    })
  {
    Ok(ms) if ms >= 0 && ms <= max_debounce_ms -> ms
    _ -> default_debounce_ms
  }
  let #(servers, refused) =
    dict.to_list(definitions)
    |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
    |> list.filter(fn(entry) { flag(entry.1, "enabled", True) })
    |> list.filter(fn(entry) { flag(entry.1, "channel", False) })
    |> list.map(fn(entry) { server(entry.0, entry.1) })
    |> result.partition
  Ok(Config(list.reverse(servers), debounce_ms, list.reverse(refused)))
}

/// One channel server as it can be opened, or its name and why it cannot.
fn server(
  name: String,
  definition: Dynamic,
) -> Result(Server, #(String, String)) {
  {
    use secret <- result.try(secrets.server(name))
    use _ <- result.try(
      servers.validate_settings(name, Some(definition), secret)
      |> result.map_error(fn(reason) { "not configured validly: " <> reason }),
    )
    use fingerprint <- result.map(servers.fingerprint(definition, secret))
    Server(name, definition, secret, fingerprint)
  }
  |> result.map_error(fn(reason) { #(name, reason) })
}

/// A boolean setting of one definition; anything else is `default`.
fn flag(definition: Dynamic, key: String, default: Bool) -> Bool {
  decode.run(definition, decode.at([key], decode.bool))
  |> result.unwrap(default)
}
