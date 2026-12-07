//// Descriptor policy in `events_wire`: descriptions longer than 4096 UTF-8
//// bytes are truncated cleanly on a Unicode scalar boundary without slicing
//// inside a multibyte character.

import albedo_bytes
import albedo_ext_mcp/events_wire
import albedo_property
import gleam/bit_array
import gleam/dynamic/decode
import gleam/json
import gleam/option.{Some}
import gleam/string
import qcheck

pub fn descriptor_description_truncates_on_utf8_scalar_boundary_test() -> Nil {
  let scalar_gen =
    qcheck.from_generators(qcheck.return("é"), [
      qcheck.return("€"),
      qcheck.return("😀"),
      qcheck.return("字"),
    ])
  let case_gen =
    qcheck.tuple3(
      qcheck.bounded_int(4090, 4100),
      scalar_gen,
      qcheck.bounded_int(0, 3),
    )

  use #(fill, scalar, tail_count) <- albedo_property.run(80, case_gen)
  let raw_desc =
    string.repeat("a", fill)
    <> scalar
    <> string.repeat("b", tail_count)
    <> scalar
  let payload_json =
    json.object([
      #("name", json.string("event.created")),
      #("description", json.string(raw_desc)),
      #("delivery", json.array(["poll"], json.string)),
      #("inputSchema", json.object([#("type", json.string("object"))])),
      #("payloadSchema", json.object([#("type", json.string("object"))])),
    ])
    |> json.to_string
  let assert Ok(payload) = json.parse(payload_json, decode.dynamic)
  let assert Ok(Some(descriptor)) = events_wire.decode_descriptor(payload)
  assert is_max_utf8_prefix(raw_desc, descriptor.description, 4096)
}

fn is_max_utf8_prefix(full: String, kept: String, limit: Int) -> Bool {
  let kept_size = string.code_unit_size(kept)
  let kept_bytes = <<kept:utf8>>
  let valid_utf8 = albedo_bytes.utf8(kept_bytes) == Ok(kept)
  case <<full:utf8>> {
    <<head:bytes-size(kept_size), rest:bytes>>
      if valid_utf8 && kept_size <= limit && head == kept_bytes
    ->
      case rest {
        <<>> -> True
        <<next:utf8_codepoint, _:bytes>> ->
          kept_size + bit_array.byte_size(<<next:utf8_codepoint>>) > limit
        _ -> False
      }
    _ -> False
  }
}
