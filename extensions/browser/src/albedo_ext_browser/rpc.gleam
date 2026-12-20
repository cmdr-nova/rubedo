//// The host calls behind the kernel's `browser` module: a spawn or attach
//// hands the daemon its CDP endpoint so the web client can watch it
//// (robot-docs/browser-view.md).

import albedo_clock
import albedo_ext_browser/registry
import albedo_sdk/location
import albedo_sdk/rpc
import gleam/bool
import gleam/dynamic
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/string

pub type Error {
  Invalid(String)
  /// The kernel runs on another machine, so its loopback is not the daemon's.
  Remote
  Registry(registry.Error)
}

/// `workspace` is the session's workspace: a remote one means the kernel,
/// and so the browser, is on another machine.
pub fn handle(
  registry: registry.Registry,
  workspace: String,
  session: String,
  method: String,
  args: dynamic.Dynamic,
) -> Result(json.Json, #(String, String)) {
  dispatch(registry, workspace, session, method, args)
  |> result.map_error(describe)
}

fn describe(error: Error) -> #(String, String) {
  case error {
    Invalid(detail) -> #("invalid", detail)
    Remote -> #(
      "remote",
      "the browser runs on another machine; only a browser on the daemon's own machine can be watched",
    )
    Registry(inner) -> registry.describe(inner)
  }
}

fn dispatch(
  registry: registry.Registry,
  workspace: String,
  session: String,
  method: String,
  args: dynamic.Dynamic,
) -> Result(json.Json, Error) {
  case method {
    "browser.register" -> {
      use record <- result.try(rpc.args(
        args,
        ["id", "endpoint", "owned", "headless"],
        register_decoder(),
        Invalid("invalid browser registration"),
      ))
      use _ <- result.try(check(record.id, record.endpoint))
      use _ <- result.try(case local_kernel(workspace) {
        True -> Ok(Nil)
        False -> Error(Remote)
      })
      case
        registry.register(
          registry,
          session,
          registry.Record(..record, registered_at: albedo_clock.system_ms()),
        )
      {
        Ok(Nil) -> Ok(json.null())
        Error(error) -> Error(Registry(error))
      }
    }
    "browser.unregister" -> {
      use id <- result.try(rpc.args(
        args,
        ["id"],
        id_decoder(),
        Invalid("invalid browser id"),
      ))
      registry.unregister(registry, session, id)
      Ok(json.null())
    }
    // How long ago a person last gave input in the browser's view, so the
    // kernel closes an idle spawned browser only when nobody drives it.
    "browser.activity" -> {
      use id <- result.try(rpc.args(
        args,
        ["id"],
        id_decoder(),
        Invalid("invalid browser id"),
      ))
      use last <- result.try(
        registry.last_input(registry, session, id)
        |> result.map_error(Registry),
      )
      let ago =
        option.map(last, fn(at) { int.max(0, albedo_clock.monotonic_ms() - at) })
      Ok(json.object([#("input_ms_ago", json.nullable(ago, json.int))]))
    }
    _ -> Error(Invalid("unsupported browser method"))
  }
}

fn check(id: String, endpoint: String) -> Result(Nil, Error) {
  use <- bool.guard(
    when: !safe_identifier(id),
    return: Error(Invalid("a browser id is 1 to 64 letters, digits, - or _")),
  )
  use <- bool.guard(
    when: !loopback_endpoint(endpoint),
    return: Error(Invalid("a browser endpoint is a ws:// url on this machine")),
  )
  Ok(Nil)
}

fn id_decoder() -> decode.Decoder(String) {
  use id <- decode.field("id", decode.string)
  decode.success(id)
}

fn register_decoder() -> decode.Decoder(registry.Record) {
  use id <- decode.field("id", decode.string)
  use endpoint <- decode.field("endpoint", decode.string)
  use owned <- decode.optional_field("owned", False, decode.bool)
  use headless <- decode.optional_field(
    "headless",
    None,
    decode.optional(decode.bool),
  )
  decode.success(registry.Record(
    id:,
    endpoint:,
    owned:,
    headless:,
    registered_at: 0,
  ))
}

/// A path segment this module writes into an address: letters, digits, `-`
/// and `_`, 1 to 64 of them.
pub fn safe_identifier(id: String) -> Bool {
  let size = string.code_unit_size(id)
  size >= 1
  && size <= 64
  && list.all(string.to_graphemes(id), fn(grapheme) {
    string.contains(identifier_characters, grapheme)
  })
}

const identifier_characters =
  "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_"

/// Whether the session's kernel runs on the daemon's own machine, the only
/// place its browser's loopback address means the same thing.
fn local_kernel(workspace: String) -> Bool {
  case location.parse(workspace) {
    Ok(location.Local(_)) -> True
    _ -> False
  }
}

/// A `ws://` url whose authority is this machine: 127.0.0.1, localhost, or
/// [::1], with a port. Anything else, or text that would not survive being
/// handed to a process, is refused.
fn loopback_endpoint(endpoint: String) -> Bool {
  case safe_text(endpoint), after_loopback_prefix(endpoint) {
    True, Ok(rest) -> {
      let #(port, path) = cut_path(rest)
      valid_port(port) && string.starts_with(path, "/")
    }
    _, _ -> False
  }
}

fn after_loopback_prefix(endpoint: String) -> Result(String, Nil) {
  [
    "ws://127.0.0.1:",
    "ws://localhost:",
    "ws://[::1]:",
  ]
  |> list.find_map(fn(prefix) {
    case string.split_once(endpoint, prefix) {
      Ok(#("", rest)) -> Ok(rest)
      _ -> Error(Nil)
    }
  })
}

fn cut_path(rest: String) -> #(String, String) {
  case string.split_once(rest, "/") {
    Ok(#(port, path)) -> #(port, "/" <> path)
    Error(Nil) -> #(rest, "")
  }
}

fn valid_port(port: String) -> Bool {
  case int.parse(port) {
    Ok(number) ->
      number >= 1
      && number <= 65_535
      && string.code_unit_size(port) <= 5
      && !string.starts_with(port, "+")
      && !string.starts_with(port, "-")
    Error(Nil) -> False
  }
}

fn safe_text(text: String) -> Bool {
  text != ""
  && string.code_unit_size(text) <= 2048
  && !string.contains(text, " ")
  && !string.contains(text, "\n")
  && !string.contains(text, "\r")
  && !string.contains(text, "\t")
}
