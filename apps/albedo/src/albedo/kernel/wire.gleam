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

/// The deepest a host reply's arrays and objects may nest. Python's
/// `json.loads` recurses once per level and raises near 1000 (992 in a 3.11
/// reader thread); the link reader refuses such a frame and detaches, and the
/// unacknowledged reply would come back on every reattach. 512 leaves room for
/// the frame's own two levels and the reader's stack, and stays far above
/// what `albedo_values` writes, which caps a value at 32 levels.
pub const max_reply_depth = 512

/// The frame answering host call `id` with `value`, the host's reply as JSON
/// text. The reply is spliced in as it came, not decoded and encoded again.
/// A reply nested deeper than `max_reply_depth` is replaced by a failed one,
/// so the kernel's call raises and its link stays up.
pub fn reply(id: String, value: String) -> String {
  let value = case nesting_depth(value) > max_reply_depth {
    True ->
      failed_reply(
        "too_deep",
        "the host reply nests deeper than "
          <> int.to_string(max_reply_depth)
          <> " levels, more than a kernel reads",
      )
    False -> value
  }
  "{\"type\":\"reply\",\"id\":"
  <> json.to_string(json.string(id))
  <> ",\"value\":"
  <> value
  <> "}"
}

/// A failed host reply, as `sdk/rpc.reply` writes one. The kernel modules sit
/// below the SDK, so they cannot call that.
pub fn failed_reply(code: String, message: String) -> String {
  json.object([
    #("ok", json.bool(False)),
    #("code", json.string(code)),
    #("message", json.string(message)),
  ])
  |> json.to_string
}

/// How deeply `text`'s arrays and objects nest, counting brackets outside
/// string literals. One linear pass over the bytes; it does not validate the
/// JSON.
pub fn nesting_depth(text: String) -> Int {
  scan_depth(<<text:utf8>>, 0, 0)
}

fn scan_depth(data: BitArray, depth: Int, deepest: Int) -> Int {
  case data {
    <<"\"":utf8, rest:bytes>> -> scan_depth(skip_string(rest), depth, deepest)
    <<"[":utf8, rest:bytes>> | <<"{":utf8, rest:bytes>> ->
      scan_depth(rest, depth + 1, int.max(deepest, depth + 1))
    <<"]":utf8, rest:bytes>> | <<"}":utf8, rest:bytes>> ->
      scan_depth(rest, depth - 1, deepest)
    <<_, rest:bytes>> -> scan_depth(rest, depth, deepest)
    _ -> deepest
  }
}

/// The bytes after the string literal `data` starts inside.
fn skip_string(data: BitArray) -> BitArray {
  case data {
    <<"\\":utf8, _, rest:bytes>> -> skip_string(rest)
    <<"\"":utf8, rest:bytes>> -> rest
    <<_, rest:bytes>> -> skip_string(rest)
    _ -> <<>>
  }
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
