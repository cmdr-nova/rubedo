//// A protocol decoder relies on three byte operations: a kept slice must not
//// pin the frame it came from, invalid UTF-8 must be refused rather than
//// passed on as text, and a line ends at whichever of LF or CR comes first.

import albedo_bytes
import gleam/bit_array
import gleam/crypto
import gleeunit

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

pub fn a_line_ends_at_the_first_lf_or_cr_test() -> Nil {
  let assert 2 = albedo_bytes.newline(<<"ab\ncd":utf8>>)
  let assert 2 = albedo_bytes.newline(<<"ab\r\ncd":utf8>>)
  let assert 1 = albedo_bytes.newline(<<"a\rb\nc":utf8>>)
  let assert -1 = albedo_bytes.newline(<<"abc":utf8>>)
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
