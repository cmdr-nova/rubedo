//// Paging a media file into reply frames (`rpc.media_page`).
////
//// Defects: a page larger than the frame the reply fits in, an offset that
//// repeats or skips bytes so the joined pages differ from the file, and a last
//// page that claims another.

import albedo_ext_discord/rpc
import albedo_property
import gleam/bit_array
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import qcheck

const cap = rpc.media_page_bytes

/// Sizes around the page boundaries, so paging covers none, one, and several.
fn sizes() -> qcheck.Generator(Int) {
  qcheck.from_generators(qcheck.return(0), [
    qcheck.return(1),
    qcheck.return(cap - 1),
    qcheck.return(cap),
    qcheck.return(cap + 1),
    qcheck.return(2 * cap + 7),
  ])
}

fn file(size: Int) -> BitArray {
  bit_array.from_string(string.repeat("albedo", size / 6 + 1))
  |> bit_array.slice(0, size)
  |> result.unwrap(<<>>)
}

fn walk(bytes: BitArray, offset: Int, pages: List(BitArray)) -> List(BitArray) {
  let assert Ok(#(page, next)) = rpc.media_page(bytes, offset)
  assert bit_array.byte_size(page) <= cap
  case next {
    Some(next) -> {
      assert next > offset
      walk(bytes, next, [page, ..pages])
    }
    None -> list.reverse([page, ..pages])
  }
}

pub fn pages_from_any_offset_join_back_to_the_file_test() -> Nil {
  use #(size, offset) <- albedo_property.run(
    60,
    qcheck.tuple2(sizes(), qcheck.bounded_int(from: 0, to: cap + 3)),
  )
  let bytes = file(size)
  let offset = int.min(offset, size)
  let tail =
    bit_array.slice(bytes, offset, size - offset) |> result.unwrap(<<>>)
  assert bit_array.concat(walk(bytes, offset, [])) == tail
}

pub fn a_page_is_one_frame_and_the_last_claims_no_next_test() -> Nil {
  use size <- albedo_property.run(60, sizes())
  let pages = walk(file(size), 0, [])
  // An empty file still answers one empty page.
  assert list.length(pages) == int.max(1, { size + cap - 1 } / cap)
  let assert Ok(#(_, next)) = rpc.media_page(file(size), 0)
  case size <= cap {
    True -> {
      assert next == None
    }
    False -> {
      assert next == Some(cap)
    }
  }
}

pub fn offsets_outside_the_file_are_refused_test() -> Nil {
  let bytes = file(9)
  assert rpc.media_page(bytes, -1)
    == Error(#("invalid", "offset must be nonnegative"))
  assert rpc.media_page(bytes, 10)
    == Error(#("invalid", "offset is past the end of that discord file"))
  assert rpc.media_page(bytes, 9) == Ok(#(<<>>, None))
}
