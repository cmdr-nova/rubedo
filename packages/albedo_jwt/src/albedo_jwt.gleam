//// JSON Web Tokens signed with RS256, RSASSA-PKCS1-v1_5 over SHA-256, as an
//// OAuth service account presents them in a JWT-bearer grant (RFC 7523).
//// The caller chooses the claims, including their times.

import albedo_protect
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/json

/// Why a key could not sign.
pub type KeyError {
  /// The PEM does not hold exactly one unencrypted RSA private key, or OTP
  /// could not sign with the key it holds.
  InvalidKey
}

/// The compact JWT `header.claims.signature` for `claims`, with the header
/// `{"alg":"RS256","typ":"JWT"}`, signed with the key in `private_key_pem`.
/// See `sign` for the keys it takes.
pub fn rs256(
  claims claims: json.Json,
  private_key_pem private_key_pem: String,
) -> Result(String, KeyError) {
  let header =
    json.object([#("alg", json.string("RS256")), #("typ", json.string("JWT"))])
  let signing_input = segment(header) <> "." <> segment(claims)
  case
    sign(
      private_key_pem: bit_array.from_string(private_key_pem),
      message: bit_array.from_string(signing_input),
    )
  {
    Ok(signature) ->
      Ok(signing_input <> "." <> bit_array.base64_url_encode(signature, False))
    Error(error) -> Error(error)
  }
}

/// The RS256 signature of `message` under the one unencrypted RSA private key
/// in `private_key_pem`, a PKCS1 `BEGIN RSA PRIVATE KEY` or a PKCS8
/// `BEGIN PRIVATE KEY` block. PKCS1 v1.5 padding is deterministic, so a key
/// and a message always give the same bytes.
pub fn sign(
  private_key_pem private_key_pem: BitArray,
  message message: BitArray,
) -> Result(BitArray, KeyError) {
  let signed =
    albedo_protect.rescue(fn() {
      case pem_decode(private_key_pem) {
        [entry] -> {
          let key = pem_entry_decode(entry)
          case is_rsa(key) {
            True -> Ok(public_key_sign(message, Sha256, key))
            False -> Error(InvalidKey)
          }
        }
        _ -> Error(InvalidKey)
      }
    })
  case signed {
    Ok(result) -> result
    Error(_) -> Error(InvalidKey)
  }
}

/// A JWT segment: `value` as JSON, base64url-encoded without padding.
fn segment(value: json.Json) -> String {
  bit_array.base64_url_encode(
    bit_array.from_string(json.to_string(value)),
    False,
  )
}

/// Whether a decoded key is the record `#'RSAPrivateKey'{}`, a tuple tagged
/// with that atom. OTP unwraps a PKCS8 RSA key into one.
fn is_rsa(key: Dynamic) -> Bool {
  decode.run(key, decode.at([0], atom.decoder()))
  == Ok(atom.create("RSAPrivateKey"))
}

type Digest {
  Sha256
}

@external(erlang, "public_key", "pem_decode")
fn pem_decode(pem: BitArray) -> List(Dynamic)

@external(erlang, "public_key", "pem_entry_decode")
fn pem_entry_decode(entry: Dynamic) -> Dynamic

@external(erlang, "public_key", "sign")
fn public_key_sign(message: BitArray, digest: Digest, key: Dynamic) -> BitArray
