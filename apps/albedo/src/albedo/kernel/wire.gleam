//// The messages a kernel's link carries (`albedo_link.py`), one JSON object
//// per 4-byte-framed packet. After the attach handshake every frame either
//// way is wrapped as `{"seq", "ack", "frame"}`: `seq` numbers it for resend
//// after a reattach, and `ack` is the highest sequence the sender has seen
//// from the other side. Acks, pings, the hello, the bridge's bundle and a
//// refusal travel unwrapped. The driver owns the sequence state.
////
//// a zero first byte marks a binary packet, since json text never starts with one.

import albedo_protect
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string_tree.{type StringTree}

/// One message from the kernel or its bridge.
pub type Incoming {
  /// A sequenced kernel frame, a JSON object, with the kernel's ack when it
  /// sent a whole number.
  Framed(seq: Int, ack: Option(Int), frame: Dynamic)
  /// An ack alone, when it is a whole number.
  Acked(ack: Option(Int))
  /// The answer to the liveness ping numbered `seq`.
  Pong(seq: Int)
  /// The kernel's hello after an attach, a JSON object.
  Hello(hello: Dynamic)
  /// The bundle digest a bridge announces for the tree it starts from.
  BridgeBundle(bundle: Dynamic)
  /// The kernel refused the attach.
  Refused(reason: Dynamic)
  Invalid
}

pub fn decode(data: BitArray) -> Incoming {
  case data {
    <<0, size:size(32), envelope:bytes-size(size), payload:bytes>> ->
      case parse(envelope) {
        Framed(seq, ack, frame) ->
          Framed(
            seq,
            ack,
            maps_put(dynamic.string("data"), dynamic.bit_array(payload), frame),
          )
        _ -> Invalid
      }
    _ -> parse(data)
  }
}

fn parse(data: BitArray) -> Incoming {
  // `json:decode` raises on malformed input, and a malformed packet must not
  // crash the driver.
  case albedo_protect.attempt(fn() { json.parse_bits(data, decode.dynamic) }) {
    Ok(Ok(message)) -> classify(message)
    _ -> Invalid
  }
}

fn classify(message: Dynamic) -> Incoming {
  let framed = {
    use seq <- decode.field("seq", decode.int)
    use frame <- decode.field("frame", object())
    use ack <- decode.then(ack())
    decode.success(Framed(seq, ack, frame))
  }
  let acked = {
    use _ <- decode.field("ack", decode.dynamic)
    use ack <- decode.then(ack())
    decode.success(Acked(ack))
  }
  let pong =
    decode.field("pong", decode.int, fn(seq) { decode.success(Pong(seq)) })
  let hello =
    decode.field("hello", object(), fn(hello) { decode.success(Hello(hello)) })
  let bridge =
    decode.subfield(["bridge", "bundle"], decode.dynamic, fn(bundle) {
      decode.success(BridgeBundle(bundle))
    })
  let refused =
    decode.field("refused", decode.dynamic, fn(reason) {
      decode.success(Refused(reason))
    })
  decode.run(
    message,
    decode.one_of(framed, [acked, pong, hello, bridge, refused]),
  )
  |> result.unwrap(Invalid)
}

/// A decoded message's `ack` when it is a whole number, as a hello carries.
pub fn ack_of(message: Dynamic) -> Option(Int) {
  decode.run(message, ack()) |> result.unwrap(None)
}

/// The `ack` field when it is a whole number.
fn ack() -> decode.Decoder(Option(Int)) {
  decode.optional_field(
    "ack",
    None,
    decode.one_of(decode.map(decode.int, Some), [decode.success(None)]),
    decode.success,
  )
}

fn object() -> decode.Decoder(Dynamic) {
  decode.new_primitive_decoder("Object", fn(value) {
    case is_map(value) {
      True -> Ok(value)
      False -> Error(value)
    }
  })
}

/// A sequenced frame, `frame` already encoded. The frame is not copied.
pub fn envelope(seq: Int, ack: Int, frame: String) -> StringTree {
  string_tree.from_strings([
    "{\"seq\":",
    int.to_string(seq),
    ",\"ack\":",
    int.to_string(ack),
    ",\"frame\":",
    frame,
    "}",
  ])
}

/// An ack of everything up to `seq`.
pub fn ack_frame(seq: Int) -> String {
  json.object([#("ack", json.int(seq))]) |> json.to_string
}

/// A liveness ping. Pings are neither sequenced nor persisted: a probe means
/// nothing after a reattach.
pub fn ping(seq: Int) -> String {
  json.object([#("ping", json.int(seq))]) |> json.to_string
}

@external(erlang, "erlang", "is_map")
fn is_map(value: Dynamic) -> Bool

@external(erlang, "maps", "put")
fn maps_put(key: Dynamic, value: Dynamic, map: Dynamic) -> Dynamic
