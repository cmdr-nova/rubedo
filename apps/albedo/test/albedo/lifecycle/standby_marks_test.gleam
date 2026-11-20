//// The standby relay copies the VM's stdout and stderr into the log and
//// splits out the flush marks the daemon writes before it halts. Output that
//// happens to contain the mark's prefix without a well-formed mark after it
//// crashed the relay on a `let assert`; it is ordinary output.

import albedo/lifecycle/standby
import albedo_property
import gleam/bit_array
import gleam/int
import gleam/list
import qcheck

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

// ---- generated streams -------------------------------------------------------

type Chunk {
  Text(BitArray)
  Flush(BitArray)
}

/// Output biased toward the mark's own bytes: proper prefixes of it, a mark
/// with a wrong terminator cut short, and zero bytes.
fn text() -> qcheck.Generator(BitArray) {
  let mark = standby.mark()
  let prefix =
    qcheck.bounded_int(1, bit_array.byte_size(mark) - 1)
    |> qcheck.map(fn(length) {
      let assert Ok(prefix) = bit_array.slice(mark, 0, length)
      prefix
    })
  let piece =
    qcheck.from_generators(qcheck.return(<<"log line\n":utf8>>), [
      qcheck.return(<<0>>),
      qcheck.return(<<"é":utf8>>),
      prefix,
    ])
  qcheck.generic_list(piece, qcheck.bounded_int(0, 4))
  |> qcheck.map(bit_array.concat)
}

/// A token of 32 bytes from a small alphabet that includes zero.
fn token() -> qcheck.Generator(BitArray) {
  qcheck.fixed_length_list_from(
    qcheck.from_generators(qcheck.return(0), [
      qcheck.return(97),
      qcheck.return(255),
    ]),
    32,
  )
  |> qcheck.map(fn(bytes) {
    list.fold(bytes, <<>>, fn(acc, byte) { <<acc:bits, byte>> })
  })
}

fn stream() -> qcheck.Generator(#(List(Chunk), List(Int))) {
  let chunk =
    qcheck.from_weighted_generators(#(3, qcheck.map(text(), Text)), [
      #(1, qcheck.map(token(), Flush)),
    ])
  qcheck.tuple2(
    qcheck.generic_list(chunk, qcheck.bounded_int(0, 8)),
    // Where reads end, as sizes of each read.
    qcheck.generic_list(qcheck.bounded_int(1, 40), qcheck.bounded_int(0, 12)),
  )
}

fn encode(chunks: List(Chunk)) -> BitArray {
  list.map(chunks, fn(chunk) {
    case chunk {
      Text(bytes) -> bytes
      Flush(token) -> <<standby.mark():bits, token:bits, 0>>
    }
  })
  |> bit_array.concat
}

/// How often the mark's prefix occurs in `data`.
fn occurrences(data: BitArray) -> Int {
  let mark = standby.mark()
  let size = bit_array.byte_size(data)
  let length = bit_array.byte_size(mark)
  int.range(
    from: 0,
    to: int.max(0, size - length + 1),
    with: 0,
    run: fn(count, at) {
      case bit_array.slice(data, at, length) == Ok(mark) {
        True -> count + 1
        False -> count
      }
    },
  )
}

/// Read `data` in reads of `sizes` (the rest in one), as the relay does,
/// carrying what each split holds back into the next read. The last held
/// bytes are output once the stream ends.
fn relay(data: BitArray, sizes: List(Int)) -> List(standby.Piece) {
  let #(reads, rest) =
    list.fold(sizes, #([], data), fn(acc, size) {
      let #(reads, rest) = acc
      let size = int.min(size, bit_array.byte_size(rest))
      let assert Ok(read) = bit_array.slice(rest, 0, size)
      let assert Ok(rest) =
        bit_array.slice(rest, size, bit_array.byte_size(rest) - size)
      #([read, ..reads], rest)
    })
  let reads = list.reverse([rest, ..reads])
  let #(pieces, held) =
    list.fold(reads, #([], <<>>), fn(acc, read) {
      let #(pieces, held) = acc
      let #(more, held) = standby.split_marks(<<held:bits, read:bits>>)
      #(list.append(pieces, more), held)
    })
  list.append(pieces, [standby.Output(held)])
}

fn outputs(pieces: List(standby.Piece)) -> BitArray {
  list.filter_map(pieces, fn(piece) {
    case piece {
      standby.Output(bytes) -> Ok(bytes)
      standby.Mark(_) -> Error(Nil)
    }
  })
  |> bit_array.concat
}

fn tokens(pieces: List(standby.Piece)) -> List(BitArray) {
  list.filter_map(pieces, fn(piece) {
    case piece {
      standby.Mark(token) -> Ok(token)
      standby.Output(_) -> Error(Nil)
    }
  })
}

/// However reads cut a stream, the relay passes its output on byte for byte
/// and answers its marks in order, as one read of the whole stream would.
/// Output that holds the mark's whole prefix outside a real mark is
/// ambiguous by design and left out.
pub fn reads_cut_anywhere_keep_output_and_marks_test() -> Nil {
  albedo_property.run(1000, stream(), fn(generated) {
    let #(chunks, sizes) = generated
    let data = encode(chunks)
    let flushes =
      list.filter_map(chunks, fn(chunk) {
        case chunk {
          Flush(token) -> Ok(token)
          Text(_) -> Error(Nil)
        }
      })
    case occurrences(data) == list.length(flushes) {
      False -> Nil
      True -> {
        let text =
          list.filter_map(chunks, fn(chunk) {
            case chunk {
              Text(bytes) -> Ok(bytes)
              Flush(_) -> Error(Nil)
            }
          })
          |> bit_array.concat
        let pieces = relay(data, sizes)
        assert outputs(pieces) == text
        assert tokens(pieces) == flushes
        assert tokens(relay(data, [])) == flushes
      }
    }
  })
}

/// Arbitrary bytes, cut anywhere, never crash the relay and lose nothing.
pub fn arbitrary_bytes_pass_through_test() -> Nil {
  let bytes =
    qcheck.generic_list(
      qcheck.from_generators(
        qcheck.map(qcheck.bounded_int(0, 255), fn(b) { <<b>> }),
        [
          qcheck.return(standby.mark()),
        ],
      ),
      qcheck.bounded_int(0, 30),
    )
    |> qcheck.map(bit_array.concat)
  albedo_property.run(
    500,
    qcheck.tuple2(
      bytes,
      qcheck.generic_list(qcheck.bounded_int(1, 9), qcheck.bounded_int(0, 8)),
    ),
    fn(generated) {
      let #(data, sizes) = generated
      assert rejoin_all(relay(data, sizes)) == data
    },
  )
}

fn rejoin_all(pieces: List(standby.Piece)) -> BitArray {
  list.map(pieces, fn(piece) {
    case piece {
      standby.Output(bytes) -> bytes
      standby.Mark(token) -> <<standby.mark():bits, token:bits, 0>>
    }
  })
  |> bit_array.concat
}
