//// Claude Code's first system block and its streaming body attestation.
//// The `cch` digits are an XXH64 of the whole request body, so they ride as
//// an attestation marker the transport fills in while it writes the body.

import albedo_bytes/digest
import albedo_bytes/scalars
import albedo_openai/attestation
import gleam/bit_array
import gleam/bool
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/result
import gleam/string

const version_salt = "59cf53e54c78"

const seed = 0x4d659218e32a3268

const mask = 0xffffffffffffffff

const p1 = 11_400_714_785_074_694_791

const p2 = 14_029_467_366_897_019_727

const p3 = 1_609_587_929_392_839_161

const p4 = 9_650_029_242_287_828_579

const p5 = 2_870_177_450_012_600_261

const digits_placeholder = "00000"

/// An XXH64 state: four lanes, the bytes not yet in a full stripe, and the
/// number of bytes absorbed.
pub opaque type State {
  State(v1: Int, v2: Int, v3: Int, v4: Int, buffer: BitArray, total: Int)
}

/// The billing header block for a Claude Code request: JSON text with the
/// body attestation marker in place of its `cch` digits.
pub fn billing_block(version: String, first_user: String) -> Json {
  let pre = header_prefix(version, first_user)
  attestation.spliced(
    before: "{\"type\":\"text\",\"text\":\"" <> escaped(pre),
    init: init,
    update: update,
    emit: emit,
    placeholder: <<digits_placeholder:utf8>>,
    after: ";\"}",
  )
}

/// The same block as plain JSON with the placeholder digits, for a request
/// no transport attests, such as a token count. It reads as many tokens as
/// the attested one, whose digits are five too.
pub fn plain_block(version: String, first_user: String) -> Json {
  json.object([
    #("type", json.string("text")),
    #(
      "text",
      json.string(
        header_prefix(version, first_user) <> digits_placeholder <> ";",
      ),
    ),
  ])
}

fn header_prefix(version: String, first_user: String) -> String {
  let units = utf16_units(first_user)
  let sample = string.concat([at(units, 4), at(units, 7), at(units, 20)])
  let suffix =
    digest.sha256(<<version_salt:utf8, sample:utf8, version:utf8>>)
    |> digest.hex
    |> scalars.take(3)
  "x-anthropic-billing-header: cc_version="
  <> version
  <> "."
  <> suffix
  <> "; cc_entrypoint=cli; cch="
}

/// The `cch` digits of a whole body.
pub fn hash(data: BitArray) -> String {
  init() |> update(data) |> emit_text
}

/// The `cch` digits of a body fed in chunks.
pub fn hash_streamed(chunks: List(BitArray)) -> String {
  list.fold(chunks, init(), update) |> emit_text
}

/// The JSON string body of `text`, without its quotes.
fn escaped(text: String) -> String {
  let encoded = <<json.to_string(json.string(text)):utf8>>
  bit_array.slice(encoded, 1, bit_array.byte_size(encoded) - 2)
  |> result.try(bit_array.to_string)
  |> result.unwrap("")
}

/// UTF-16 code units, as Claude Code's JavaScript indexes a string.
fn utf16_units(text: String) -> List(Int) {
  text
  |> string.to_utf_codepoints
  |> list.flat_map(fn(codepoint) {
    case string.utf_codepoint_to_int(codepoint) {
      value if value >= 0x10000 -> {
        let offset = value - 0x10000
        [
          0xD800 + int.bitwise_shift_right(offset, 10),
          0xDC00 + int.bitwise_and(offset, 0x3FF),
        ]
      }
      value -> [value]
    }
  })
}

/// The character at code unit `index`, or `0` past the end or on half of a
/// surrogate pair.
fn at(units: List(Int), index: Int) -> String {
  case list.drop(units, index) {
    [unit, ..] if unit < 0xD800 || unit > 0xDFFF ->
      case string.utf_codepoint(unit) {
        Ok(codepoint) -> string.from_utf_codepoints([codepoint])
        Error(Nil) -> "0"
      }
    _ -> "0"
  }
}

fn init() -> State {
  State(u(seed + p1 + p2), u(seed + p2), seed, u(seed - p1), <<>>, 0)
}

fn update(state: State, data: BitArray) -> State {
  let size = bit_array.byte_size(data)
  let need = 32 - bit_array.byte_size(state.buffer)
  use <- bool.lazy_guard(when: size < need, return: fn() {
    State(
      ..state,
      buffer: bit_array.append(state.buffer, data),
      total: state.total + size,
    )
  })
  case
    bit_array.slice(data, 0, need),
    bit_array.slice(data, need, size - need)
  {
    Ok(fill), Ok(rest) ->
      case bit_array.append(state.buffer, fill) {
        <<
          lane1:little-size(64),
          lane2:little-size(64),
          lane3:little-size(64),
          lane4:little-size(64),
        >> -> {
          let #(v1, v2, v3, v4, tail) =
            lanes(
              rest,
              round(state.v1, lane1),
              round(state.v2, lane2),
              round(state.v3, lane3),
              round(state.v4, lane4),
            )
          State(v1, v2, v3, v4, tail, state.total + size)
        }
        _ -> fallback_update(state, data, size)
      }
    _, _ -> fallback_update(state, data, size)
  }
}

fn fallback_update(state: State, data: BitArray, size: Int) -> State {
  let #(v1, v2, v3, v4, tail) =
    lanes(
      bit_array.append(state.buffer, data),
      state.v1,
      state.v2,
      state.v3,
      state.v4,
    )
  State(v1, v2, v3, v4, tail, state.total + size)
}

fn lanes(
  data: BitArray,
  v1: Int,
  v2: Int,
  v3: Int,
  v4: Int,
) -> #(Int, Int, Int, Int, BitArray) {
  case data {
    <<
      a:little-size(64),
      b:little-size(64),
      c:little-size(64),
      d:little-size(64),
      rest:bytes,
    >> -> lanes(rest, round(v1, a), round(v2, b), round(v3, c), round(v4, d))
    _ -> #(v1, v2, v3, v4, data)
  }
}

fn emit(state: State) -> BitArray {
  <<emit_text(state):utf8>>
}

fn emit_text(state: State) -> String {
  final(state)
  |> int.bitwise_and(0xfffff)
  |> int.to_base16
  |> string.lowercase
  |> string.pad_start(5, "0")
}

fn final(state: State) -> Int {
  let State(v1, v2, v3, v4, buffer, total) = state
  case total >= 32 {
    True -> {
      let hash = u(rol(v1, 1) + rol(v2, 7) + rol(v3, 12) + rol(v4, 18))
      let acc =
        hash |> merge(v1, _) |> merge(v2, _) |> merge(v3, _) |> merge(v4, _)
      chunks(buffer, u(acc + total))
    }
    False -> chunks(buffer, u(u(seed + p5) + total))
  }
}

fn round(acc: Int, word: Int) -> Int {
  u(rol(u(acc + u(word * p2)), 31) * p1)
}

fn merge(value: Int, acc: Int) -> Int {
  u(int.bitwise_exclusive_or(acc, round(0, value)) * p1 + p4)
}

fn chunks(data: BitArray, hash: Int) -> Int {
  case data {
    <<word:little-size(64), rest:bytes>> ->
      chunks(
        rest,
        u(rol(int.bitwise_exclusive_or(hash, round(0, word)), 27) * p1 + p4),
      )
    <<word:little-size(32), rest:bytes>> ->
      chunks(
        rest,
        u(rol(int.bitwise_exclusive_or(hash, u(word * p1)), 23) * p2 + p3),
      )
    <<byte, rest:bytes>> ->
      chunks(
        rest,
        u(rol(int.bitwise_exclusive_or(hash, u(byte * p5)), 11) * p1),
      )
    _ -> avalanche(hash)
  }
}

fn avalanche(hash: Int) -> Int {
  let h1 =
    u(int.bitwise_exclusive_or(hash, int.bitwise_shift_right(hash, 33)) * p2)
  let h2 = u(int.bitwise_exclusive_or(h1, int.bitwise_shift_right(h1, 29)) * p3)
  u(int.bitwise_exclusive_or(h2, int.bitwise_shift_right(h2, 32)))
}

fn rol(n: Int, bits: Int) -> Int {
  u(int.bitwise_or(
    int.bitwise_shift_left(n, bits),
    int.bitwise_shift_right(n, 64 - bits),
  ))
}

fn u(n: Int) -> Int {
  int.bitwise_and(n, mask)
}
