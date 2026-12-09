//// A protocol decoder relies on byte operations: a kept slice must not pin the
//// frame it came from, invalid UTF-8 must be refused or lossily decoded
//// following Unicode maximal-subpart U+FFFD replacement without crashing on
//// unaligned bitarrays or copying valid UTF-8, and a line ends at whichever of
//// LF or CR comes first.

import albedo_bytes
import albedo_property
import gleam/bit_array
import gleam/crypto
import gleam/list
import gleam/string
import gleeunit
import qcheck

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn a_small_slice_of_a_large_binary_is_copied_test() -> Nil {
  let frame = crypto.strong_random_bytes(200_000)
  // The VM itself copies a slice under 64 bytes.
  let assert Ok(slice) = bit_array.slice(frame, 100_000, 1000)
  let assert 200_000 = referenced_size(slice)
  let assert 1000 = referenced_size(albedo_bytes.compact(slice))
  let small = <<"kept":utf8>>
  let assert True = albedo_bytes.compact(small) == small
  Nil
}

pub fn utf8_refuses_invalid_bytes_test() -> Nil {
  let assert Ok("héllo") = albedo_bytes.utf8(<<"héllo":utf8>>)
  let assert Error(Nil) = albedo_bytes.utf8(<<0xff, 0xfe>>)
  let assert Error(Nil) = albedo_bytes.utf8(<<"ab":utf8, 0xc3>>)
  Nil
}

pub fn utf8_lossy_round_trips_valid_utf8_without_copying_test() -> Nil {
  albedo_property.run(100, qcheck.string(), fn(text) {
    assert albedo_bytes.utf8_lossy(<<text:utf8>>) == text
  })

  let scalar_gen =
    qcheck.from_weighted_generators(#(3, qcheck.return("a")), [
      #(1, qcheck.return("\u{0000}")),
      #(2, qcheck.return("é")),
      #(2, qcheck.return("a\u{0301}")),
      #(2, qcheck.return("€")),
      #(2, qcheck.return("🙂")),
    ])
  let mixed_valid_gen =
    albedo_property.sequence([#(1, scalar_gen)], 0, 40)
    |> qcheck.map(string.concat)
  albedo_property.run(100, mixed_valid_gen, fn(text) {
    assert albedo_bytes.utf8_lossy(<<text:utf8>>) == text
  })

  // Fast path returns the valid UTF-8 sub-binary without copying.
  let frame = <<string.repeat("hé😀€", 20_000):utf8>>
  let frame_ref = referenced_size(frame)
  assert frame_ref >= 200_000
  let assert Ok(slice) = bit_array.slice(frame, 100_000, 1000)
  assert referenced_size(slice) == frame_ref
  let text = albedo_bytes.utf8_lossy(slice)
  assert albedo_bytes.utf8(<<text:utf8>>) == Ok(text)
  assert referenced_size(<<text:utf8>>) == frame_ref
}

pub fn utf8_lossy_handles_arbitrary_and_unaligned_bit_arrays_test() -> Nil {
  albedo_property.run(200, qcheck.bit_array(), fn(bytes) {
    let text = albedo_bytes.utf8_lossy(bytes)
    assert albedo_bytes.utf8(<<text:utf8>>) == Ok(text)
  })

  let prefix_gen = mixed_bytes_generator()
  let unaligned_gen =
    qcheck.tuple3(
      prefix_gen,
      qcheck.bounded_int(1, 7),
      qcheck.bounded_int(0, 127),
    )
  albedo_property.run(150, unaligned_gen, fn(item) {
    let #(prefix, tail_len, tail_bits) = item
    let bits = <<prefix:bits, tail_bits:size(tail_len)>>
    let text = albedo_bytes.utf8_lossy(bits)
    assert albedo_bytes.utf8(<<text:utf8>>) == Ok(text)
    assert text == albedo_bytes.utf8_lossy(prefix) <> "\u{FFFD}"
  })
}

pub fn utf8_lossy_follows_unicode_maximal_subpart_rules_test() -> Nil {
  albedo_property.run(200, qcheck.byte_aligned_bit_array(), fn(bytes) {
    let actual = albedo_bytes.utf8_lossy(bytes)
    assert albedo_bytes.utf8(<<actual:utf8>>) == Ok(actual)
    assert actual == reference_utf8_lossy(bytes)
  })

  albedo_property.run(200, mixed_bytes_generator(), fn(bytes) {
    let actual = albedo_bytes.utf8_lossy(bytes)
    assert albedo_bytes.utf8(<<actual:utf8>>) == Ok(actual)
    assert actual == reference_utf8_lossy(bytes)
  })

  // Structured segments separated by valid UTF-8 verify exact U+FFFD counts
  // per maximal ill-formed subpart and preservation of surrounding text.
  let valid_gen =
    qcheck.from_generators(qcheck.return("a"), [
      qcheck.return("é"),
      qcheck.return("€"),
      qcheck.return("🙂"),
      qcheck.return("ab\n"),
    ])
  let ill_formed_gen =
    qcheck.from_generators(qcheck.return(#(<<0x80>>, 1)), [
      qcheck.return(#(<<0xBF>>, 1)),
      qcheck.return(#(<<0xC0, 0xAF>>, 2)),
      qcheck.return(#(<<0xC1, 0x80>>, 2)),
      qcheck.return(#(<<0xC2>>, 1)),
      qcheck.return(#(<<0xDF>>, 1)),
      qcheck.return(#(<<0xE0, 0xA0>>, 1)),
      qcheck.return(#(<<0xE2, 0x82>>, 1)),
      qcheck.return(#(<<0xED, 0x9F>>, 1)),
      qcheck.return(#(<<0xE0, 0x9F>>, 2)),
      qcheck.return(#(<<0xED, 0xA0>>, 2)),
      qcheck.return(#(<<0xE0, 0x80, 0xAF>>, 3)),
      qcheck.return(#(<<0xED, 0xA0, 0x80>>, 3)),
      qcheck.return(#(<<0xED, 0xBF, 0xBF>>, 3)),
      qcheck.return(#(<<0xF0, 0x90>>, 1)),
      qcheck.return(#(<<0xF1, 0x80>>, 1)),
      qcheck.return(#(<<0xF4, 0x8F>>, 1)),
      qcheck.return(#(<<0xF0, 0x90, 0x80>>, 1)),
      qcheck.return(#(<<0xF1, 0x80, 0xBF>>, 1)),
      qcheck.return(#(<<0xF4, 0x8F, 0x80>>, 1)),
      qcheck.return(#(<<0xF0, 0x8F>>, 2)),
      qcheck.return(#(<<0xF4, 0x90>>, 2)),
      qcheck.return(#(<<0xF0, 0x80, 0x80, 0xAF>>, 4)),
      qcheck.return(#(<<0xF4, 0x90, 0x80, 0x80>>, 4)),
      qcheck.return(#(<<0xF5>>, 1)),
      qcheck.return(#(<<0xFF>>, 1)),
      qcheck.return(#(<<0xE1, 0x80, 0xE2, 0xF0, 0x91, 0x92, 0xF1, 0xBF>>, 4)),
    ])
  let segment_gen = qcheck.tuple2(ill_formed_gen, valid_gen)
  let framed_gen = albedo_property.sequence([#(1, segment_gen)], 1, 16)
  albedo_property.run(150, framed_gen, fn(segments) {
    let input =
      list.flat_map(segments, fn(seg) {
        let #(#(bad, _), ok) = seg
        [<<ok:utf8>>, bad, <<ok:utf8>>]
      })
      |> bit_array.concat
    let expected =
      list.flat_map(segments, fn(seg) {
        let #(#(_, count), ok) = seg
        [ok, string.repeat("\u{FFFD}", count), ok]
      })
      |> string.concat
    assert albedo_bytes.utf8_lossy(input) == expected
  })
}

fn mixed_bytes_generator() -> qcheck.Generator(BitArray) {
  let chunk_gen =
    qcheck.from_weighted_generators(#(3, qcheck.return(<<"a":utf8>>)), [
      #(2, qcheck.return(<<"é":utf8>>)),
      #(2, qcheck.return(<<"€":utf8>>)),
      #(2, qcheck.return(<<"🙂":utf8>>)),
      #(1, qcheck.return(<<0x00>>)),
      #(1, qcheck.return(<<0x7F>>)),
      #(2, qcheck.return(<<0x80>>)),
      #(1, qcheck.return(<<0x8F>>)),
      #(1, qcheck.return(<<0x90>>)),
      #(1, qcheck.return(<<0x9F>>)),
      #(1, qcheck.return(<<0xA0>>)),
      #(1, qcheck.return(<<0xBF>>)),
      #(1, qcheck.return(<<0xC0>>)),
      #(1, qcheck.return(<<0xC1>>)),
      #(1, qcheck.return(<<0xC2>>)),
      #(1, qcheck.return(<<0xDF>>)),
      #(2, qcheck.return(<<0xE0>>)),
      #(1, qcheck.return(<<0xE1>>)),
      #(2, qcheck.return(<<0xED>>)),
      #(1, qcheck.return(<<0xEE>>)),
      #(2, qcheck.return(<<0xF0>>)),
      #(1, qcheck.return(<<0xF1>>)),
      #(2, qcheck.return(<<0xF4>>)),
      #(1, qcheck.return(<<0xF5>>)),
      #(2, qcheck.return(<<0xFF>>)),
      #(2, qcheck.return(<<0xE0, 0xA0>>)),
      #(2, qcheck.return(<<0xE2, 0x82>>)),
      #(2, qcheck.return(<<0xF0, 0x90>>)),
      #(2, qcheck.return(<<0xF0, 0x90, 0x80>>)),
      #(2, qcheck.return(<<0xED, 0xA0, 0x80>>)),
      #(2, qcheck.return(<<0xF4, 0x90, 0x80, 0x80>>)),
    ])
  albedo_property.sequence([#(1, chunk_gen)], 0, 20)
  |> qcheck.map(bit_array.concat)
}

fn reference_utf8_lossy(bytes: BitArray) -> String {
  decode_byte_list(bytes_to_ints(bytes, []), [])
  |> string.from_utf_codepoints
}

fn bytes_to_ints(bytes: BitArray, acc: List(Int)) -> List(Int) {
  case bytes {
    <<byte, rest:bytes>> -> bytes_to_ints(rest, [byte, ..acc])
    _ -> list.reverse(acc)
  }
}

fn decode_byte_list(
  bytes: List(Int),
  acc: List(UtfCodepoint),
) -> List(UtfCodepoint) {
  let assert Ok(fffd) = string.utf_codepoint(0xFFFD)
  case bytes {
    [] -> list.reverse(acc)
    [b1, ..rest] if b1 <= 0x7F -> {
      let assert Ok(cp) = string.utf_codepoint(b1)
      decode_byte_list(rest, [cp, ..acc])
    }
    [b1, b2, ..rest] if b1 >= 0xC2 && b1 <= 0xDF && b2 >= 0x80 && b2 <= 0xBF -> {
      let value = { { b1 - 0xC0 } * 64 } + { b2 - 0x80 }
      let assert Ok(cp) = string.utf_codepoint(value)
      decode_byte_list(rest, [cp, ..acc])
    }
    [b1, b2, ..rest] if b1 >= 0xE0 && b1 <= 0xEF && b2 >= 0x80 && b2 <= 0xBF ->
      case { b1 == 0xE0 && b2 < 0xA0 } || { b1 == 0xED && b2 > 0x9F } {
        True -> decode_byte_list([b2, ..rest], [fffd, ..acc])
        False ->
          case rest {
            [b3, ..tail] if b3 >= 0x80 && b3 <= 0xBF -> {
              let value =
                { { b1 - 0xE0 } * 4096 }
                + { { b2 - 0x80 } * 64 }
                + { b3 - 0x80 }
              let assert Ok(cp) = string.utf_codepoint(value)
              decode_byte_list(tail, [cp, ..acc])
            }
            _ -> decode_byte_list(rest, [fffd, ..acc])
          }
      }
    [b1, b2, ..rest] if b1 >= 0xF0 && b1 <= 0xF4 && b2 >= 0x80 && b2 <= 0xBF ->
      case { b1 == 0xF0 && b2 < 0x90 } || { b1 == 0xF4 && b2 > 0x8F } {
        True -> decode_byte_list([b2, ..rest], [fffd, ..acc])
        False ->
          case rest {
            [b3, b4, ..tail]
              if b3 >= 0x80 && b3 <= 0xBF && b4 >= 0x80 && b4 <= 0xBF
            -> {
              let value =
                { { b1 - 0xF0 } * 262_144 }
                + { { b2 - 0x80 } * 4096 }
                + { { b3 - 0x80 } * 64 }
                + { b4 - 0x80 }
              let assert Ok(cp) = string.utf_codepoint(value)
              decode_byte_list(tail, [cp, ..acc])
            }
            [b3, ..tail] if b3 >= 0x80 && b3 <= 0xBF ->
              decode_byte_list(tail, [fffd, ..acc])
            _ -> decode_byte_list(rest, [fffd, ..acc])
          }
      }
    [_, ..rest] -> decode_byte_list(rest, [fffd, ..acc])
  }
}

pub fn a_line_ends_at_the_first_lf_or_cr_test() -> Nil {
  let assert 2 = albedo_bytes.newline(<<"ab\ncd":utf8>>)
  let assert 2 = albedo_bytes.newline(<<"ab\r\ncd":utf8>>)
  let assert 1 = albedo_bytes.newline(<<"a\rb\nc":utf8>>)
  let assert -1 = albedo_bytes.newline(<<"abc":utf8>>)
  Nil
}

pub fn base64_decode_round_trips_and_refuses_invalid_input_test() -> Nil {
  albedo_property.run(100, qcheck.byte_aligned_bit_array(), fn(bytes) {
    let encoded = bit_array.base64_encode(bytes, True)
    assert albedo_bytes.base64_decode(encoded) == Ok(bytes)
    assert albedo_bytes.base64_decode(" " <> encoded <> "\n") == Ok(bytes)
  })
  // Requires standard padding and refuses URL-safe alphabet and invalid chars.
  let assert Error(Nil) = albedo_bytes.base64_decode("YQ")
  let assert Error(Nil) = albedo_bytes.base64_decode("AAAB-vv8_f7_AQ==")
  let assert Error(Nil) = albedo_bytes.base64_decode("not base64!")
  Nil
}

pub fn base64_url_decodes_with_or_without_padding_test() -> Nil {
  let assert Ok(<<0, 0, 1, 250, 251, 252, 253, 254, 255, 1>>) =
    albedo_bytes.base64_url_decode("AAAB-vv8_f7_AQ")
  let assert Ok(<<"a":utf8>>) = albedo_bytes.base64_url_decode("YQ==")
  let assert Error(Nil) = albedo_bytes.base64_url_decode("not base64!")
  Nil
}

@external(erlang, "binary", "referenced_byte_size")
fn referenced_size(bytes: BitArray) -> Int

/// Output a program or peer controls is decoded only up to its limit, and a
/// cut inside a multibyte character becomes U+FFFD.
pub fn utf8_lossy_prefix_decodes_only_the_limit_test() -> Nil {
  // An optional partial trailing byte: 0 to 7 bits.
  let gen =
    qcheck.tuple3(
      mixed_bytes_generator(),
      qcheck.tuple2(qcheck.bounded_int(0, 7), qcheck.bounded_int(0, 127)),
      qcheck.bounded_int(0, 64),
    )
  albedo_property.run(300, gen, fn(item) {
    let #(aligned, #(tail_len, tail_bits), limit) = item
    let bytes = <<aligned:bits, tail_bits:size(tail_len)>>
    let whole = bit_array.byte_size(aligned)
    // The partial byte, when there is one, is byte `whole + 1`.
    let expected = case limit > whole {
      True -> albedo_bytes.utf8_lossy(bytes)
      False -> {
        let assert Ok(prefix) = bit_array.slice(aligned, 0, limit)
        albedo_bytes.utf8_lossy(prefix)
      }
    }
    assert albedo_bytes.utf8_lossy_prefix(bytes, limit) == expected
  })
  assert albedo_bytes.utf8_lossy_prefix(<<65, 66, 1:1>>, 1) == "A"
  assert albedo_bytes.utf8_lossy_prefix(<<65, 66, 1:1>>, 0) == ""
}
