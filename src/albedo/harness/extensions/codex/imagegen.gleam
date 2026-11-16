//// Subscription-backed image driver. No retry or paid API fallback.

import albedo/harness/extensions/codex/imagegen_config
import albedo/harness/extensions/codex/images
import albedo/harness/sdk/imagegen
import albedo/harness/sdk/network
import albedo/harness/sdk/network_context
import albedo/harness/sdk/profiles as configuration
import albedo/harness/sdk/settings
import albedo/text_scalars
import gleam/bool
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

type Access =
  fn(String, String, String) -> Result(#(String, String), String)

/// The active composition supplies admission and validated, resolved images.
pub fn provider(access: Access) -> imagegen.Provider {
  imagegen.Provider("codex", "ChatGPT", fn(request) {
    generate(request, access)
  })
}

fn generate(
  request: imagegen.Request,
  access: Access,
) -> Result(imagegen.Output, String) {
  use config <- result.try(settings.load_section(imagegen_config.section()))
  let home = settings.home()
  // A reasoning profile for another provider must not select a Codex account.
  let profile = case configuration.named(home, request.profile) {
    Ok(provider) if provider.extension == "codex" -> provider.name
    _ -> ""
  }
  use route <- result.try(network.resolve_model(
    profile,
    network.Extension("codex"),
  ))
  use <- network_context.with_route(route)
  use #(token, account) <- result.try(access(home, request.session, profile))
  let refs =
    list.map(request.references, fn(image) {
      json.object([
        #(
          "image_url",
          json.string("data:" <> image.mime_type <> ";base64," <> image.data),
        ),
      ])
    })
  let fields = [
    #("model", json.string(config.model)),
    #("prompt", json.string(request.prompt)),
    #("n", json.int(1)),
    #("size", json.string("auto")),
    #("quality", json.string("auto")),
    #(
      "background",
      json.string(case request.transparent {
        True -> "transparent"
        False -> "opaque"
      }),
    ),
  ]
  let #(path, fields) = case refs {
    [] -> #("/images/generations", fields)
    _ -> #("/images/edits", [
      #("images", json.preprocessed_array(refs)),
      ..fields
    ])
  }
  let body = json.to_string(json.object(fields))
  use #(status, request_id, reply) <- result.try(images.post(
    string.remove_suffix(config.endpoint, "/") <> path,
    token,
    account,
    request.session,
    request.call_id,
    body,
  ))
  let suffix = " (request_id=" <> request_id <> ")"
  use <- bool.guard(
    status < 200 || status >= 300,
    Error(
      "Codex image generation HTTP "
      <> int.to_string(status)
      <> error_message(reply)
      <> suffix
      <> "; request was not retried",
    ),
  )
  let decoder = {
    use data <- decode.then(decode.at(
      ["data"],
      decode.list({
        use data <- decode.field("b64_json", decode.string)
        use id <- decode.optional_field(
          "generation_id",
          None,
          decode.optional(decode.string),
        )
        decode.success(#(data, id))
      }),
    ))
    decode.success(data)
  }
  use data <- result.try(
    json.parse(reply, decoder)
    |> result.replace_error(
      "unreadable Codex image response"
      <> suffix
      <> "; outcome unknown; do not automatically retry",
    ),
  )
  case data {
    [#(data, generation)] -> {
      use <- bool.guard(
        string.byte_size(option.unwrap(generation, "")) > 1024
          || string.byte_size(request_id) > 1024,
        Error("Codex image metadata exceeds limit; do not retry"),
      )
      use <- bool.guard(
        data == "" || string.byte_size(data) > 6_990_508,
        Error(
          "Codex returned empty or oversized image"
          <> suffix
          <> "; do not automatically retry",
        ),
      )
      Ok(imagegen.Output(
        data: data,
        mime_type: "image/png",
        request_id: case request_id {
          "" -> None
          _ -> Some(request_id)
        },
        generation_id: generation,
      ))
    }
    _ ->
      Error(
        "Codex must return one bounded image"
        <> suffix
        <> "; do not automatically retry",
      )
  }
}

fn error_message(reply: String) -> String {
  case json.parse(reply, decode.at(["error", "message"], decode.string)) {
    Ok(message) -> ": " <> text_scalars.take(message, 500)
    Error(_) -> ""
  }
}
