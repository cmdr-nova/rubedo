//// Configured endpoints for durable Events subscriptions. Editor overlays are
//// deliberately excluded: their credentials and definitions are not durable.

import albedo_ext_mcp/client
import albedo_ext_mcp/endpoint
import albedo_ext_mcp/events_ledger
import albedo_ext_mcp/events_wire
import albedo_ext_mcp/secrets
import albedo_ext_mcp/servers
import albedo_protect
import albedo_sdk/settings
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/option.{type Option, Some}
import gleam/result

pub type Config {
  Config(definition: Dynamic, secret: Dynamic, fingerprint: String)
}

pub fn read(server: String) -> Result(Config, String) {
  use section <- result.try(settings.read_extension_section(
    settings.home(),
    "mcp",
  ))
  use definitions <- result.try(
    dict.get(section, "servers")
    |> result.replace_error("no configured MCP servers")
    |> result.try(fn(value) {
      decode.run(value, decode.dict(decode.string, decode.dynamic))
      |> result.replace_error("invalid MCP server definitions")
    }),
  )
  use definition <- result.try(
    dict.get(definitions, server)
    |> result.replace_error("unknown configured MCP server"),
  )
  use enabled <- result.try(
    decode.run(
      definition,
      decode.optional_field("enabled", True, decode.bool, decode.success),
    )
    |> result.replace_error("invalid MCP enabled flag"),
  )
  case enabled {
    False -> Error("MCP server is disabled")
    True -> {
      use secret <- result.try(secrets.server(server))
      use _ <- result.try(servers.validate_settings(
        server,
        Some(definition),
        secret,
      ))
      use fingerprint <- result.map(servers.fingerprint(definition, secret))
      Config(definition, secret, fingerprint)
    }
  }
}

pub fn open(
  server: String,
  config: Config,
  session: Option(client.Identity),
) -> Result(endpoint.Endpoint, client.Failure) {
  endpoint.open(
    server,
    config.definition,
    config.secret,
    endpoint.Owner(process.self()),
    session,
  )
  |> result.map_error(fn(refusal) {
    case refusal {
      endpoint.Unreachable -> client.Lost("MCP Events server is unavailable")
      endpoint.SignIn(reason) -> client.Unauthorized(reason)
      endpoint.Incompatible(reason) -> client.Lost(reason)
    }
  })
}

/// Close temporary discovery/bootstrap clients on either result.
pub fn with_endpoint(
  server: String,
  session: Option(client.Identity),
  run: fn(Config, endpoint.Endpoint) -> Result(a, String),
) -> Result(a, String) {
  use config <- result.try(read(server))
  use connection <- result.try(
    open(server, config, session) |> result.map_error(events_wire.failure_text),
  )
  let answer =
    albedo_protect.attempt(fn() { run(config, connection) })
    |> result.unwrap(Error("MCP Events request failed"))
  endpoint.close(connection)
  answer
}

/// Durable Events reservations count paused subscriptions too.
pub fn session_limit() -> settings.Setting(Int) {
  settings.whole(
    "maxEventSubscriptionsPerSession",
    "Events per session",
    "Maximum saved MCP Events subscriptions per session.",
    64,
    1,
    1024,
  )
}

pub fn total_limit() -> settings.Setting(Int) {
  settings.whole(
    "maxEventSubscriptions",
    "Events per daemon",
    "Maximum saved MCP Events subscriptions in this daemon.",
    1024,
    1,
    4096,
  )
}

pub fn limits() -> Result(events_ledger.Limits, String) {
  let decoder = {
    use per_session <- settings.value(session_limit())
    use overall <- settings.value(total_limit())
    decode.success(events_ledger.Limits(per_session, overall))
  }
  settings.load("mcp", decoder, events_ledger.Limits(64, 1024))
}
