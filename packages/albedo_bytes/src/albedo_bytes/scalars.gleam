//// Unicode scalar limits, independent of grapheme boundaries.

import gleam/bit_array
import gleam/bool
import gleam/int
import gleam/list
import gleam/string

pub fn length(text: String) -> Int {
  count(<<text:utf8>>, 0)
}

fn count(bytes: BitArray, total: Int) -> Int {
  case bytes {
    <<_:utf8_codepoint, rest:bytes>> -> count(rest, total + 1)
    _ -> total
  }
}

pub fn take(text: String, count: Int) -> String {
  let bytes = <<text:utf8>>
  let rest = skip(bytes, int.max(0, count))
  let size = bit_array.byte_size(bytes) - bit_array.byte_size(rest)
  case bytes {
    <<prefix:bytes-size(size), _:bytes>> -> copied_text(prefix)
    _ -> copied_text(bytes)
  }
}

/// Return the longest prefix of `text` of at most `max_bytes` UTF-8 bytes
/// ending on a Unicode scalar boundary, copied so it does not keep `text`
/// alive.
pub fn take_bytes(text: String, max_bytes: Int) -> String {
  use <- bool.guard(when: max_bytes <= 0, return: "")
  use <- bool.lazy_guard(
    when: string.code_unit_size(text) <= max_bytes,
    return: fn() { copy_text(text) },
  )
  let end = scalar_boundary_at_or_before(text, max_bytes)
  copied_text(binary_part(text, 0, end))
}

fn scalar_boundary_at_or_before(text: String, index: Int) -> Int {
  use <- bool.guard(
    when: index <= 0 || !is_continuation(byte_at(text, index)),
    return: index,
  )
  scalar_boundary_at_or_before(text, index - 1)
}

fn is_continuation(byte: Int) -> Bool {
  int.bitwise_and(byte, 0xC0) == 0x80
}

/// `count` scalars starting `from` scalars in, copied so the slice does not
/// keep `text` alive.
pub fn slice(text: String, from: Int, count: Int) -> String {
  let start = skip(<<text:utf8>>, int.max(0, from))
  let rest = skip(start, int.max(0, count))
  let size = bit_array.byte_size(start) - bit_array.byte_size(rest)
  case start {
    <<part:bytes-size(size), _:bytes>> -> copied_text(part)
    _ -> copied_text(start)
  }
}

/// Split text into nonempty chunks of at most `size` scalars. A size below
/// one selects one scalar per chunk. Each chunk owns only its own bytes.
pub fn chunks(text: String, size: Int) -> List(String) {
  split_chunks(<<text:utf8>>, int.max(size, 1), [])
}

fn split_chunks(bytes: BitArray, size: Int, acc: List(String)) -> List(String) {
  case bytes {
    <<>> -> list.reverse(acc)
    _ -> {
      let rest = skip(bytes, size)
      let len = bit_array.byte_size(bytes) - bit_array.byte_size(rest)
      case bytes {
        <<part:bytes-size(len), _:bytes>> ->
          split_chunks(rest, size, [copied_text(part), ..acc])
        _ -> list.reverse([copied_text(bytes), ..acc])
      }
    }
  }
}

pub fn drop(text: String, count: Int) -> String {
  copied_text(skip(<<text:utf8>>, int.max(0, count)))
}

pub fn tail(text: String, count: Int) -> String {
  // A scalar is at least a byte, so text this short is already its own tail.
  case string.code_unit_size(text) <= count {
    True -> copy_text(text)
    False -> drop(text, int.max(0, length(text) - int.max(0, count)))
  }
}

fn skip(bytes: BitArray, count: Int) -> BitArray {
  case count, bytes {
    0, _ -> bytes
    _, <<_:utf8_codepoint, rest:bytes>> -> skip(rest, count - 1)
    _, _ -> <<>>
  }
}

// A bounded preview must not keep its source binary alive. The bytes are a
// slice of valid text at scalar boundaries, so the copy is valid text too.
@external(erlang, "binary", "copy")
fn copied_text(bytes: BitArray) -> String

@external(erlang, "binary", "copy")
fn copy_text(text: String) -> String

@external(erlang, "binary", "at")
fn byte_at(text: String, index: Int) -> Int

@external(erlang, "binary", "part")
fn binary_part(text: String, start: Int, length: Int) -> BitArray
