//// A contiguous replay window. Appends evict only what exceeds the budget;
//// they never walk or copy the whole window for every streamed token.

import gleam/bool
import gleam/dict.{type Dict}
import gleam/json
import gleam/string

/// Every replay must fit one response (1 MiB) with room for the batch's own
/// fields, so the window keeps no more bytes than this.
pub const budget = 1_015_808

pub opaque type Buffer {
  Buffer(oldest: Int, entries: Dict(Int, #(json.Json, Int)), bytes: Int)
}

pub fn new() -> Buffer {
  Buffer(1, dict.new(), 0)
}

/// The session supplies consecutive sequence numbers, starting at one.
pub fn push(buffer: Buffer, sequence: Int, event: json.Json) -> Buffer {
  // Kept encoded: one binary is a fraction of the iodata tree it came as.
  let event = encoded(event)
  let size = string.code_unit_size(json.to_string(event))
  case size > budget {
    // An unretained event is a gap: even a client one event behind must reset.
    True -> Buffer(sequence + 1, dict.new(), 0)
    False ->
      trim(Buffer(
        buffer.oldest,
        dict.insert(buffer.entries, sequence, #(event, size)),
        buffer.bytes + size,
      ))
  }
}

fn trim(buffer: Buffer) -> Buffer {
  use <- bool.guard(
    when: dict.size(buffer.entries) <= 256 && buffer.bytes <= budget,
    return: buffer,
  )
  case dict.get(buffer.entries, buffer.oldest) {
    Ok(#(_, size)) ->
      trim(Buffer(
        buffer.oldest + 1,
        dict.delete(buffer.entries, buffer.oldest),
        buffer.bytes - size,
      ))
    Error(Nil) -> buffer
  }
}

/// The event as one binary, which is still a valid `Json` on Erlang.
@external(erlang, "erlang", "iolist_to_binary")
fn encoded(event: json.Json) -> json.Json

/// Events in wire order, or a gap requiring a durable transcript reset.
pub fn since(
  buffer: Buffer,
  after: Int,
  sequence: Int,
) -> Result(List(json.Json), Nil) {
  use <- bool.guard(
    when: after < 0 || after > sequence || after < buffer.oldest - 1,
    return: Error(Nil),
  )
  collect_since(buffer.entries, sequence, after, [])
}

fn collect_since(
  entries: Dict(Int, #(json.Json, Int)),
  cursor: Int,
  after: Int,
  acc: List(json.Json),
) -> Result(List(json.Json), Nil) {
  use <- bool.guard(when: cursor <= after, return: Ok(acc))
  case dict.get(entries, cursor) {
    Ok(#(event, _)) -> collect_since(entries, cursor - 1, after, [event, ..acc])
    Error(Nil) -> Error(Nil)
  }
}
