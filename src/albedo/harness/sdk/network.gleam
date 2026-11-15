//// Outbound routes from the `network` settings section: `proxy` is the
//// default for every service, `services` overrides it per service, and
//// `profiles` overrides both for a provider profile's model requests.

import albedo/harness/sdk/settings
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri

pub type Scheme {
  Socks5
  Socks5h
  HttpConnect
}

pub type Route {
  Direct
  Proxy(scheme: Scheme, host: String, port: Int)
}

/// The service ids `services` accepts, as `resolve` takes them. Provider
/// and search extensions use their extension id.
const service_ids = [
  "discord", "colab", "mcp", "models", "anthropic-api", "antigravity", "bedrock",
  "claude", "codex", "exa", "github-copilot", "mistral", "openai", "opencode-go",
  "opencode-zen", "perplexity", "vertex",
]

/// `direct`, or `socks5://host:port` (local DNS), `socks5h://host:port`
/// (the proxy resolves names) or `http://host:port` (CONNECT).
pub fn parse(url: String) -> Result(Route, String) {
  use <- bool.guard(url == "direct", Ok(Direct))
  use parsed <- result.try(
    uri.parse(url) |> result.replace_error("invalid proxy URL"),
  )
  use scheme <- result.try(case parsed.scheme {
    Some("socks5") -> Ok(Socks5)
    Some("socks5h") -> Ok(Socks5h)
    Some("http") -> Ok(HttpConnect)
    _ -> Error("proxy scheme must be socks5, socks5h, or http")
  })
  case parsed {
    uri.Uri(userinfo: Some(_), ..) ->
      Error("proxy URL must not contain a user or password")
    uri.Uri(
      host: Some(host),
      port: Some(port),
      path: "",
      query: None,
      fragment: None,
      ..,
    )
      if host != "" && port > 0 && port <= 65_535
    -> Ok(Proxy(scheme, host, port))
    uri.Uri(path: "", query: None, fragment: None, ..) ->
      Error("proxy URL requires a host and a port")
    _ -> Error("proxy URL must not contain a path, query, or fragment")
  }
}

/// The saved `network` section.
pub opaque type Network {
  Network(
    proxies: Dict(String, String),
    proxy: Option(String),
    services: Dict(String, String),
    profiles: Dict(String, String),
  )
}

const route_grammar = "direct, a name from Proxies, or a proxy URL"

fn proxies() -> settings.Setting(Dict(String, String)) {
  settings.map(
    "proxies",
    "Proxies",
    "Proxies a route can name: socks5://host:port, socks5h://host:port (the proxy resolves names) or http://host:port (CONNECT).",
  )
}

fn proxy() -> settings.Setting(Option(String)) {
  settings.optional_text(
    "proxy",
    "Proxy",
    "The route for every service: "
      <> route_grammar
      <> ". Unset connects directly.",
  )
}

fn services() -> settings.Setting(Dict(String, String)) {
  settings.map(
    "services",
    "Services",
    "A route per service, overriding Proxy: "
      <> route_grammar
      <> ". Services: "
      <> string.join(service_ids, ", ")
      <> ".",
  )
}

fn profiles() -> settings.Setting(Dict(String, String)) {
  settings.map(
    "profiles",
    "Profiles",
    "A route per provider profile for its model requests, overriding its service: "
      <> route_grammar
      <> ".",
  )
}

/// The `network` section, refusing unknown services and proxy names.
pub fn section() -> settings.Section(Network) {
  settings.section(
    "network",
    "Outbound network",
    settings.Tools,
    [
      settings.field(proxies()),
      settings.field(proxy()),
      settings.field(services()),
      settings.field(profiles()),
    ],
    {
      use proxies <- settings.value(proxies())
      use proxy <- settings.value(proxy())
      use services <- settings.value(services())
      use profiles <- settings.value(profiles())
      decode.success(Network(proxies, proxy, services, profiles))
    },
    check,
  )
}

fn check(network: Network) -> Result(Network, String) {
  use _ <- result.try(
    dict.to_list(network.proxies)
    |> list.try_each(fn(entry) {
      parse(entry.1)
      |> result.map_error(fn(reason) {
        "network proxies " <> entry.0 <> ": " <> reason
      })
    }),
  )
  use _ <- result.try(
    dict.keys(network.services)
    |> list.try_each(fn(service) {
      use <- bool.guard(list.contains(service_ids, service), Ok(Nil))
      Error(
        "network services: unknown service "
        <> service
        <> "; services are "
        <> string.join(service_ids, ", "),
      )
    }),
  )
  [
    option.values([network.proxy]) |> list.map(fn(value) { #("proxy", value) }),
    labelled("services ", network.services),
    labelled("profiles ", network.profiles),
  ]
  |> list.flatten
  |> list.try_each(fn(entry) {
    route(network, entry.1)
    |> result.map_error(fn(reason) { "network " <> entry.0 <> ": " <> reason })
  })
  |> result.replace(network)
}

fn labelled(
  prefix: String,
  routes: Dict(String, String),
) -> List(#(String, String)) {
  dict.to_list(routes)
  |> list.map(fn(entry) { #(prefix <> entry.0, entry.1) })
}

fn route(network: Network, value: String) -> Result(Route, String) {
  use <- bool.guard(
    value == "direct" || string.contains(value, "://"),
    parse(value),
  )
  dict.get(network.proxies, value)
  |> result.replace_error("no proxy named " <> value)
  |> result.try(parse)
}

/// `services[service]`, else `proxy`, else direct. An invalid saved value is
/// an error, never a direct connection.
pub fn resolve(service: String) -> Result(Route, String) {
  use network <- result.try(settings.load_section(section()))
  first(network, [dict.get(network.services, service)])
}

/// A model request's route: `profiles[profile]`, else `resolve(service)`.
pub fn resolve_model(
  profile: String,
  service: String,
) -> Result(Route, String) {
  use network <- result.try(settings.load_section(section()))
  first(network, [
    dict.get(network.profiles, profile),
    dict.get(network.services, service),
  ])
}

fn first(
  network: Network,
  routes: List(Result(String, Nil)),
) -> Result(Route, String) {
  case list.find_map(routes, fn(found) { found }), network.proxy {
    Ok(value), _ | Error(_), Some(value) -> route(network, value)
    Error(_), None -> Ok(Direct)
  }
}

/// `host:port`, with an IPv6 literal in brackets.
pub fn authority(host: String, port: Int) -> String {
  case string.contains(host, ":") {
    True -> "[" <> host <> "]:" <> int.to_string(port)
    False -> host <> ":" <> int.to_string(port)
  }
}

/// Null for direct, else `{"url": ...}`, as the Python helpers read it.
pub fn encode(route: Route) -> json.Json {
  case route {
    Direct -> json.null()
    Proxy(scheme, host, port) -> {
      let scheme = case scheme {
        Socks5 -> "socks5"
        Socks5h -> "socks5h"
        HttpConnect -> "http"
      }
      json.object([
        #("url", json.string(scheme <> "://" <> authority(host, port))),
      ])
    }
  }
}
