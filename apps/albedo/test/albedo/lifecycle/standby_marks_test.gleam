//// The standby relay copies the VM's stdout and stderr into the log and
//// splits out the flush marks the daemon writes before it halts. Output that
//// happens to contain the mark's prefix without a well-formed mark after it
//// crashed the relay on a `let assert`; it is ordinary output.

import albedo/lifecycle/standby
import gleam/bit_array
import gleam/int
import gleam/list

fn rejoin(data: BitArray) -> BitArray {
  let #(pieces, held) = standby.split_marks(data)
  list.map(pieces, fn(piece) {
    case piece {
      standby.Output(bytes) -> bytes
      standby.Mark(token) -> <<standby.mark():bits, token:bits, 0>>
    }
  })
  |> bit_array.concat
  |> bit_array.append(held)
}

pub fn a_malformed_mark_is_output_test() -> Nil {
  let token = <<"0123456789abcdef0123456789abcdef":utf8>>
  // Every terminator but zero, with enough bytes after it to be judged.
  int.range(from: 1, to: 256, with: [], run: list.prepend)
  |> list.each(fn(byte) {
    let data = <<"a":utf8, standby.mark():bits, token:bits, byte, "tail":utf8>>
    let #(pieces, held) = standby.split_marks(data)
    assert list.all(pieces, fn(piece) {
      case piece {
        standby.Output(_) -> True
        standby.Mark(_) -> False
      }
    })
      as int.to_string(byte)
    assert rejoin(data) == data
    assert held == <<>>
  })
}

pub fn a_mark_after_a_malformed_one_is_found_test() -> Nil {
  let token = <<"0123456789abcdef0123456789abcdef":utf8>>
  let bad = <<standby.mark():bits, token:bits, 1>>
  let good = <<standby.mark():bits, token:bits, 0>>
  let #(pieces, held) = standby.split_marks(<<bad:bits, good:bits, "x":utf8>>)
  assert list.contains(pieces, standby.Mark(token))
  assert rejoin(<<bad:bits, good:bits, "x":utf8>>)
    == <<bad:bits, good:bits, "x":utf8>>
  assert held == <<>>
}
