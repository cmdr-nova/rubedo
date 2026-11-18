//// the model check waits for the message, since the session may switch models first.

import albedo/attachments/media_uploads
import albedo/http/http_acp
import albedo/http/http_api
import albedo/http/http_wire
import albedo/refusal
import albedo/session/registry.{type Config, type Message}
import albedo/storage/operations
import albedo/usage/usage
import albedo_clock
import albedo_model as types
import albedo_sdk/http_api as sdk_http_api
import gleam/erlang/process.{type Subject}
import gleam/http/request
import gleam/http/response
import gleam/json
import gleam/list
import gleam/result
import gleam/string
import mist

/// a clip's bound, since pictures past theirs are refused only after reading.
pub const body_limit = types.max_clip_bytes

pub fn put(
  config: Config,
  registry: Subject(Message),
  id: String,
  upload_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use _ <- result.try(
      operations.validate_id(upload_id, usage.now())
      |> result.map_error(refusal.failure),
    )
    use mime_type <- result.try(media_type(req))
    use _ <- result.try(http_acp.guard(registry, id))
    use _ <- result.try(
      registry.lookup(registry, id) |> result.map_error(refusal.failure),
    )
    use upload <- result.try(
      media_uploads.save(
        config.home,
        id,
        upload_id,
        mime_type,
        req.body,
        albedo_clock.system_seconds(),
      )
      |> result.map_error(refusal.failure),
    )
    let #(mime_type, width, height, bytes) = types.image_meta(upload.image)
    Ok(sdk_http_api.reply(
      200,
      json.object([
        #("id", json.string(upload_id)),
        #("mime_type", json.string(mime_type)),
        #("width", json.int(width)),
        #("height", json.int(height)),
        #("size", json.int(bytes)),
        #(
          "expires_at",
          http_wire.timestamp(
            { upload.written_seconds + media_uploads.retention_seconds } * 1000,
          ),
        ),
      ]),
    ))
  }
  http_api.answer(outcome)
}

fn media_type(
  req: request.Request(BitArray),
) -> Result(String, sdk_http_api.Failure) {
  request.get_header(req, "content-type")
  |> result.try(fn(value) { string.split(value, ";") |> list.first })
  |> result.map(fn(value) { string.lowercase(string.trim(value)) })
  |> result.replace_error(refusal.failure(refusal.UploadUntyped))
}
