//// Hashes, encodings and ids that callers store or send. A change of hex
//// case, padding or bit layout would break a stored row or an upstream cache
//// without failing anything else, so each value here is pinned to an expected
//// encoding. The seeds cover empty input, Unicode text, leading zero bytes,
//// and a random id's alphabet.

import albedo_bytes/digest
import albedo_bytes/ids
import gleam/list
import gleam/string
import gleeunit/should

const unicode = "héllo wörld ✓ 🚀"

/// SHA-256 of this seed begins with a zero byte.
const zero_sha256 = "seed-93"

const lower_hex = "0123456789abcdef"

const url_alphabet =
  "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"

fn only(text: String, allowed: String) -> Bool {
  text
  |> string.to_graphemes
  |> list.all(fn(char) { string.contains(allowed, char) })
}

fn sha256_hex(text: String) -> String {
  digest.sha256(<<text:utf8>>) |> digest.hex
}

pub fn sha256_hex_matches_stored_digests_test() -> Nil {
  sha256_hex("")
  |> should.equal(
    "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
  )
  sha256_hex(unicode)
  |> should.equal(
    "c1a19c07e61550d4eb0bec9e7259bbf521b29ef90cede8cc2b5170f4046a7373",
  )
  sha256_hex(zero_sha256)
  |> should.equal(
    "00f05cfecece11c31532119ada1dc2c85a47c28553c20462834a7241852dae2e",
  )
}

pub fn sha1_hex_keeps_leading_zeros_test() -> Nil {
  digest.sha1(<<"":utf8>>)
  |> digest.hex
  |> should.equal("da39a3ee5e6b4b0d3255bfef95601890afd80709")
  digest.sha1(<<"seed-244":utf8>>)
  |> digest.hex
  |> should.equal("00bc9f79aeb6346203a80a37d9bbcb3c9d593b86")
}

pub fn base64_is_padded_standard_test() -> Nil {
  digest.base64(<<>>) |> should.equal("")
  digest.base64(<<"a":utf8>>) |> should.equal("YQ==")
  digest.base64(<<"ab":utf8>>) |> should.equal("YWI=")
  digest.base64(<<unicode:utf8>>)
  |> should.equal("aMOpbGxvIHfDtnJsZCDinJMg8J+agA==")
  digest.base64(<<0, 0, 1, 250, 251, 252, 253, 254, 255>>)
  |> should.equal("AAAB+vv8/f7/")
}

pub fn base64_url_is_unpadded_and_url_safe_test() -> Nil {
  let bytes = <<0, 0, 1, 250, 251, 252, 253, 254, 255, 1>>
  let text = digest.base64_url(bytes)
  text |> should.equal("AAAB-vv8_f7_AQ")
}

pub fn hmac_sha256_matches_signed_webhooks_test() -> Nil {
  digest.hmac_sha256(<<>>, <<>>)
  |> digest.hex
  |> should.equal(
    "b613679a0814d9ec772f95d778c35fc5ff1697c493715653c6c712144292c5ad",
  )
  digest.hmac_sha256(<<"{\"event\":\"push\"}":utf8>>, <<unicode:utf8>>)
  |> digest.hex
  |> should.equal(
    "3a8c46851a448660228bb8d6ffaa4fd93498e9e932bfc7d32f1548b1bcf97dba",
  )
}

pub fn seeded_uuid_keeps_the_version_and_variant_layout_test() -> Nil {
  ids.seeded_uuid("") |> should.equal("e3b0c442-98fc-4c14-9afb-f4c8996fb924")
  ids.seeded_uuid("session-1")
  |> should.equal("84097828-fc31-48c8-9292-10df48901a85")
  ids.seeded_uuid(unicode)
  |> should.equal("c1a19c07-e615-40d4-ab0b-ec9e7259bbf5")
  ids.seeded_uuid(zero_sha256)
  |> should.equal("00f05cfe-cece-41c3-9532-119ada1dc2c8")
}

pub fn random_ids_have_their_length_and_alphabet_test() -> Nil {
  let hex = ids.random_hex(16)
  string.length(hex) |> should.equal(32)
  only(hex, lower_hex) |> should.be_true
  let url = ids.random_url(32)
  string.length(url) |> should.equal(43)
  only(url, url_alphabet) |> should.be_true
  ids.random_hex(16) |> should.not_equal(hex)
  let first = ids.unique_int()
  let second = ids.unique_int()
  { first > 0 && second > 0 && first != second } |> should.be_true
}
