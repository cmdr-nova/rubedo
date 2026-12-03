//// The kernel's host calls: a method and native arguments in, and
//// `{"ok": true, "value"}` or `{"ok": false, "code", "message"}` out.

import albedo_sdk/host
import albedo_sdk/http_api
import albedo_sdk/settings
import albedo_sdk/settings_documents
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

/// Hands each call to the route whose namespace prefixes its method.
pub fn handle(
  routes: List(host.Route),
  context: host.Context,
  method: String,
  args: Dynamic,
) -> String {
  let found =
    list.find(routes, fn(route) { string.starts_with(method, route.0 <> ".") })
  case found {
    Ok(#(_, run)) -> run(context, method, args)
    Error(_) -> Error(#("unavailable", "extension capability unavailable"))
  }
  |> reply
}

/// Decode an argument object with exactly the declared set of possible keys.
pub fn args(
  value: Dynamic,
  allowed: List(String),
  decoder: decode.Decoder(a),
  invalid: e,
) -> Result(a, e) {
  use _ <- result.try(fields(value, allowed, invalid))
  decode.run(value, decoder) |> result.replace_error(invalid)
}

/// Validate only the object shape when a caller decodes projections separately.
pub fn fields(
  value: Dynamic,
  allowed: List(String),
  invalid: e,
) -> Result(Nil, e) {
  http_api.object_fields(value, allowed) |> result.replace_error(invalid)
}

/// Serves one call: dispatches on its method, mapping errors to their code and message.
pub fn serve(
  method: String,
  args: Dynamic,
  dispatch: fn(String, Dynamic) -> Result(Json, e),
  describe: fn(e) -> #(String, String),
) -> Result(Json, #(String, String)) {
  dispatch(method, args)
  |> result.map_error(describe)
}

/// Serialize a host-call result to the kernel envelope: ok and value on
/// success, or ok=false with code and message on failure.
pub fn reply(answer: Result(Json, #(String, String))) -> String {
  case answer {
    Ok(value) -> json.object([#("ok", json.bool(True)), #("value", value)])
    Error(#(code, message)) ->
      json.object([
        #("ok", json.bool(False)),
        #("code", json.string(error_code(code))),
        #("message", json.string(message)),
      ])
  }
  |> json.to_string
}

/// The stable kernel error codes. An extension-specific failure retains
/// its diagnostic message and is reported as a failed operation.
fn error_code(code: String) -> String {
  case code {
    "invalid"
    | "unknown_method"
    | "unavailable"
    | "not_found"
    | "denied"
    | "conflict"
    | "moved"
    | "unauthorized"
    | "overloaded"
    | "storage"
    | "timeout"
    | "finished"
    | "image_unavailable" -> code
    "unknown" -> "not_found"
    "full" -> "overloaded"
    _ -> "failed"
  }
}

/// Read only the named string settings for a binding. Later sections
/// override earlier ones, including the legacy SSH defaults for remote.
pub fn settings_route(
  namespace: String,
  sections: List(String),
  keys: List(String),
) -> host.Route {
  #(namespace, fn(_, method, arguments) {
    use _ <- result.try(case method == namespace <> ".settings" {
      True -> Ok(Nil)
      False -> Error(#("unknown_method", "Unknown method: " <> method))
    })
    use _ <- result.try(
      fields(arguments, [], #("invalid", "expected no arguments")),
    )
    let invalid = fn(message) { #("invalid", message) }
    use document <- result.try(
      settings_documents.read(settings.home(), "extensions.json")
      |> result.map_error(invalid),
    )
    use values <- result.try(
      list.try_fold(sections, dict.new(), fn(values, section) {
        let decoder =
          decode.optional_field(
            section,
            None,
            decode.optional(decode.dict(decode.string, decode.dynamic)),
            decode.success,
          )
        case decode.run(document, decoder) {
          Ok(None) -> Ok(values)
          Ok(Some(fields)) -> Ok(dict.merge(values, fields))
          Error(_) -> Error(section <> " settings must be an object")
        }
      })
      |> result.map_error(invalid),
    )
    list.try_fold(keys, [], fn(fields, key) {
      case dict.get(values, key) {
        Error(Nil) -> Ok(fields)
        Ok(raw) ->
          decode.run(raw, decode.string)
          |> result.map(fn(value) { [#(key, json.string(value)), ..fields] })
          |> result.replace_error(#(
            "invalid",
            namespace <> "." <> key <> " must be a string",
          ))
      }
    })
    |> result.map(json.object)
  })
}
