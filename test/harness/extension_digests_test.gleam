//// Hashes and ids that extensions store or send.
////
//// Webhook signatures, proxy conversation names, Antigravity session numbers,
//// and stored credential fields all leave the daemon as text. A change of hex
//// case or bit layout would break a stored row or an upstream cache without
//// failing a scenario, so each value here is pinned to an expected encoding.
//// The seeds cover empty input, Unicode text, leading zero bytes, and signed
//// 64-bit overflow. albedo_bytes tests the digests and ids they build on.

import albedo/harness/extensions/antigravity/wire as antigravity_wire
import albedo/harness/extensions/proxy/extension as proxy
import albedo/harness/extensions/webhooks/ledger as webhooks
import albedo/harness/sdk/credentials
import gleam/dynamic
import gleam/dynamic/decode
import gleam/string
import gleeunit/should

const unicode = "héllo wörld ✓ 🚀"

/// SHA-256 of this seed begins with a zero byte.
const zero_sha256 = "seed-93"

const body = <<"{\"event\":\"push\"}":utf8>>

const mac = "fa9ac3de029f5e967d289328ce5f550d49367ea440a4277db76c94951c370cfc"

pub fn webhook_signature_accepts_the_hmac_after_the_prefix_test() -> Nil {
  webhooks.verify(body, "sha256=" <> mac, "s3cr3t", "sha256=")
  |> should.be_true
  // Hex decoding has always accepted either case.
  webhooks.verify(body, "sha256=" <> string.uppercase(mac), "s3cr3t", "sha256=")
  |> should.be_true
  webhooks.verify(body, mac, "s3cr3t", "") |> should.be_true
}

pub fn webhook_signature_rejects_malformed_or_wrong_headers_test() -> Nil {
  let check = fn(signature, secret) {
    webhooks.verify(body, signature, secret, "sha256=")
  }
  check("sha1=" <> mac, "s3cr3t") |> should.be_false
  check(mac, "s3cr3t") |> should.be_false
  check("sha256=" <> string.slice(mac, 0, 62), "s3cr3t") |> should.be_false
  check("sha256=" <> mac <> "00", "s3cr3t") |> should.be_false
  check("sha256=" <> string.slice(mac, 0, 63) <> "g", "s3cr3t")
  |> should.be_false
  check("sha256=" <> mac, "other") |> should.be_false
  check("", "s3cr3t") |> should.be_false
}

pub fn proxy_conversation_names_twelve_digest_bytes_test() -> Nil {
  proxy.conversation("") |> should.equal("proxy-e3b0c44298fc1c149afbf4c8")
  proxy.conversation(unicode) |> should.equal("proxy-c1a19c07e61550d4eb0bec9e")
  proxy.conversation(zero_sha256)
  |> should.equal("proxy-00f05cfecece11c31532119a")
}

pub fn antigravity_session_number_matches_signed_fnv1a64_test() -> Nil {
  antigravity_wire.session_number("hello world")
  |> should.equal("8618312879776256743")
  antigravity_wire.session_number("seed-0")
  |> should.equal("-3293997480711204455")
  antigravity_wire.session_number(zero_sha256)
  |> should.equal("-9217408853894395433")
  antigravity_wire.session_number("") |> should.equal("-3750763034362895579")
  antigravity_wire.session_number(unicode)
  |> should.equal("-8847811134071694416")
}

pub fn credential_text_reads_only_string_fields_test() -> Nil {
  let credential =
    dynamic.properties([
      #(dynamic.string("apiKey"), dynamic.string("sk-1")),
      #(dynamic.string("label"), dynamic.int(5)),
    ])
  credentials.text(credential, "apiKey") |> should.equal("sk-1")
  credentials.text(credential, "label") |> should.equal("")
  credentials.text(credential, "missing") |> should.equal("")
  credentials.text(dynamic.string("not a map"), "apiKey") |> should.equal("")
  let lenient = {
    use key <- decode.optional_field("apiKey", "", credentials.lenient_text())
    use label <- decode.optional_field("label", "", credentials.lenient_text())
    decode.success(#(key, label))
  }
  decode.run(credential, lenient) |> should.equal(Ok(#("sk-1", "")))
}

@external(erlang, "albedo_sdk_c_test_support", "webhook_headers")
pub fn non_binary_webhook_headers_are_false_test() -> Nil
