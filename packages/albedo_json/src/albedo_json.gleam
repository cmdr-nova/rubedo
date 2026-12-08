//// JSON through OTP's `json` module, for input that must be exactly one JSON
//// value: `decode` refuses an object that names a key twice and a value
//// followed by anything but whitespace, which `gleam/json` accepts. `encode`
//// and `to_json` write a native term, such as a decoded value, as JSON.
////
//// A decoded object is a map with string keys, an array a list, a string a
//// binary, `true` and `false` booleans, and `null` the atom `null`.

import albedo_bytes/term
import albedo_protect
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom.{type Atom}
import gleam/json

/// Why `decode` refused its input.
pub type DecodeError {
  /// The input does not start with a complete JSON value.
  Invalid
  /// A JSON value is followed by more than whitespace.
  TrailingContent
  /// An object names the same key twice.
  DuplicateKey
}

/// The one JSON value in `bytes`, surrounded by whitespace at most.
pub fn decode(bytes: BitArray) -> Result(Dynamic, DecodeError) {
  let decoded =
    albedo_protect.rescue(fn() {
      let #(value, _, rest) = otp_decode(bytes, Nil, decoders())
      #(value, trim(rest))
    })
  case decoded {
    Ok(#(value, <<>>)) -> Ok(value)
    Ok(_) -> Error(TrailingContent)
    Error(crash) ->
      case crash.reason == atom.to_dynamic(duplicate_key()) {
        True -> Error(DuplicateKey)
        False -> Error(Invalid)
      }
  }
}

/// `value` as JSON text.
pub fn encode(value: Dynamic) -> String {
  iolist_to_binary(otp_encode(value))
}

/// `value` as a `gleam/json` value, so it can sit inside one built there.
pub fn to_json(value: Dynamic) -> json.Json {
  // gleam/json keeps encoded JSON as iodata, so encoded text is one already.
  as_json(encode(value))
}

/// The callbacks `json:decode/3` builds objects with. Pushing a key the
/// object already holds raises `duplicate_key`, which ends the decode.
fn decoders() -> Dict(Atom, Dynamic) {
  dict.from_list([
    #(atom.create("object_start"), term.to_dynamic(fn(_) { dict.new() })),
    #(
      atom.create("object_push"),
      term.to_dynamic(
        fn(key: String, value: Dynamic, object: Dict(String, Dynamic)) {
          case dict.has_key(object, key) {
            True -> error(duplicate_key())
            False -> dict.insert(object, key, value)
          }
        },
      ),
    ),
    #(
      atom.create("object_finish"),
      term.to_dynamic(fn(object: Dict(String, Dynamic), parent: Dynamic) {
        #(object, parent)
      }),
    ),
  ])
}

fn duplicate_key() -> Atom {
  atom.create("duplicate_key")
}

@external(erlang, "json", "decode")
fn otp_decode(
  bytes: BitArray,
  accumulator: Nil,
  decoders: Dict(Atom, Dynamic),
) -> #(Dynamic, Nil, BitArray)

@external(erlang, "json", "encode")
fn otp_encode(value: Dynamic) -> Dynamic

@external(erlang, "erlang", "iolist_to_binary")
fn iolist_to_binary(data: Dynamic) -> String

/// `string:trim/1`, which strips leading and trailing whitespace.
@external(erlang, "string", "trim")
fn trim(bytes: BitArray) -> BitArray

@external(erlang, "erlang", "error")
fn error(reason: Atom) -> a

@external(erlang, "gleam_stdlib", "identity")
fn as_json(encoded: String) -> json.Json
