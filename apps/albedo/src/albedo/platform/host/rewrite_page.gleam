//// A page of old rows on its way to a smaller form. It is read and packed
//// outside the writer, which then only saves it, so the next page can be made
//// ready meanwhile.

import albedo_process
import albedo_process/parallel
import gleam/bit_array
import gleam/int
import gleam/list
import gleam/option.{type Option}
import gleam/result
import sqlight

/// Rows and decoded bytes read at a time. The writer holds one page's rows in
/// a transaction, so a request waits at most about that long behind it.
pub const rows = 512

pub const bytes = 4_194_304

/// The rows still to read: those after `after`, up to `through`.
pub type Span {
  Span(after: Int, through: Int)
}

pub type Page {
  Page(
    /// The last position the page covers, or `None` when the span holds no
    /// more rows.
    last: Option(Int),
    /// Saves the page in the caller's transaction and answers the bytes it
    /// took out. Sessions run meanwhile, so it must leave alone a row that
    /// changed after the page was read.
    save: fn(sqlight.Connection) -> Result(Int, String),
  )
}

/// `pack` over `items`, split across the VM's schedulers at low priority, so a
/// running turn goes first. `pack` answers one value for each item it keeps,
/// in order.
pub fn spread(
  items: List(a),
  pack: fn(List(a)) -> List(b),
) -> Result(List(b), String) {
  let workers = system_info(SchedulersOnline)
  let size = int.max(1, { list.length(items) + workers - 1 } / workers)
  list.sized_chunk(items, size)
  |> parallel.map(workers, fn(chunk) {
    albedo_process.lower_priority()
    Ok(pack(chunk))
  })
  |> result.all
  |> result.map(list.flatten)
}

/// `values` as one blob, and where each one's bytes are in it: its position,
/// counted from 1 as SQLite's `substr` does, and its size. A statement that
/// takes a page as a few blobs costs far less than binding every row.
pub fn joined(values: List(BitArray)) -> #(BitArray, List(#(Int, Int))) {
  let #(_, places) =
    list.map_fold(values, 1, fn(at, value) {
      let size = bit_array.byte_size(value)
      #(at + size, #(at, size))
    })
  #(bit_array.concat(values), places)
}

type SystemItem {
  SchedulersOnline
}

@external(erlang, "erlang", "system_info")
fn system_info(item: SystemItem) -> Int
