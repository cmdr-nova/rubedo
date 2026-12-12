//// A profile of the Anthropic API extension with `uploadImages` sends each
//// picture to the gateway's Files API once, then by the file id it
//// answered, as albedo's proxy serves it. The defects: a picture sent inline
//// after its upload, uploaded again on the next request, or uploaded to a
//// gateway that did not ask for it.

import albedo/support/http_request
import albedo/support/scratch
import albedo/support/tcp
import albedo_bytes
import albedo_ext_anthropic_api/wire
import albedo_model as types
import albedo_openai
import albedo_protect
import albedo_sdk/anthropic_files as files
import gleam/bit_array
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/option.{None, Some}
import gleam/string

/// A whole 2x3 PNG.
const png = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAADCAIAAAA2iEnWAAAAAElFTkSuQmCC"

const stream =
  "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"type\":\"message\",\"role\":\"assistant\",\"content\":[],\"model\":\"m\",\"stop_reason\":null,\"usage\":{\"input_tokens\":1,\"output_tokens\":0}}}\n\nevent: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\nevent: message_stop\ndata: {\"type\":\"message_stop\"}\n\n"

pub fn uploaded_pictures_go_by_file_id_test() -> Nil {
  let home = scratch.directory("anthropic-api-files-")
  let assert Ok(listener) =
    tcp.listen(0, [
      tcp.Binary,
      tcp.Active(False),
      tcp.Packet(tcp.HttpBin),
      tcp.Ip(tcp.loopback),
    ])
  let base = "http://127.0.0.1:" <> int.to_string(tcp.port(listener)) <> "/v1"
  let seen = process.new_subject()
  let server = process.spawn_unlinked(fn() { serve(listener, seen) })
  use <- albedo_protect.finally(after: fn() {
    let _ = tcp.close(listener)
    process.kill(server)
    scratch.cleanup(home)
  })
  let client = albedo_openai.client(types.ChatCompletions, base, "proxy-key")
  let store = Some(files.Store(home, "anthropic-api"))
  let assert Ok(image) = types.image("image/png", png, 2, 3, 67)
  let request =
    types.Request(
      "claude/claude-opus-5-5",
      None,
      [types.UserImage("look", [image])],
      [],
      Some(64),
      types.defaults,
    )
  let assert Ok(_) =
    wire.stream(store, client, request, fn(_) { types.Continue })
  let assert Ok(#("/v1/files", upload)) = process.receive(seen, 10_000)
  assert string.contains(upload, "filename=\"image.png\"")
  let assert Ok(#("/v1/messages", first)) = process.receive(seen, 10_000)
  assert string.contains(first, "\"file_id\":\"file_gw\"")
  assert !string.contains(first, png)
  // The next request reuses the upload.
  let assert Ok(_) =
    wire.stream(store, client, request, fn(_) { types.Continue })
  let assert Ok(#("/v1/messages", second)) = process.receive(seen, 10_000)
  assert string.contains(second, "\"file_id\":\"file_gw\"")
  // Without the setting the picture goes inline and nothing is uploaded.
  let assert Ok(_) =
    wire.stream(None, client, request, fn(_) { types.Continue })
  let assert Ok(#("/v1/messages", inline)) = process.receive(seen, 10_000)
  assert string.contains(inline, png)
  Nil
}

/// Answers each connection's one request: a file id for an upload, a
/// finished stream for Messages, reporting the path and body to `seen`.
fn serve(listener: tcp.Socket, seen: Subject(#(String, String))) -> Nil {
  let assert Ok(socket) = tcp.accept(listener)
  let assert Ok(request) = http_request.read(socket, 10_000)
  assert request.method == "POST"
  process.send(seen, #(request.path, albedo_bytes.utf8_lossy(request.body)))
  let #(kind, body) = case request.path {
    "/v1/files" -> #("application/json", "{\"id\":\"file_gw\"}")
    _ -> #("text/event-stream", stream)
  }
  let assert Ok(Nil) =
    tcp.send(
      socket,
      http_request.response(
        200,
        [#("content-type", kind)],
        bit_array.from_string(body),
      ),
    )
  let _ = tcp.close(socket)
  serve(listener, seen)
}
