//// The CA roots albedo's TLS clients trust: the OS store without the roots
//// an incident has made unsafe. A platform may distrust a root in its own
//// verifier and leave it in the store OTP reads (macOS revokes during trust
//// evaluation), so OTP keeps trusting it until it is listed here.
////
//// This is albedo's trust policy, so it is core's: OS store discovery, the
//// blocked roots, the bundle albedo's own environment names, and the PEM
//// it publishes under its home for the programs it starts. The SDK's TLS
//// clients read `cacerts` only through the host resources
//// (`sdk/host_resources.trusted_roots`), which `host_install` fills.

import albedo/harness/sdk/settings
import albedo_bytes/digest
import albedo_bytes/term_codec
import albedo_env
import albedo_protect
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/charlist.{type Charlist}
import gleam/int
import gleam/list
import gleam/result

/// SHA-256 of each blocked root's SubjectPublicKeyInfo, so every
/// certificate for the key is caught however a store encodes it. emSign ECC
/// Root CA - G3 and AAA Certificate Services (Comodo) both signed the eMudhra
/// TLS intermediates whose keys leaked in 2026-10.
const blocked = [
  <<
    0x8D417DB2DD8BF5E3084D1E3F196D583849D81BDD4C00C70B9D39369E96B8C782:size(256),
  >>,
  <<
    0xBD153ED7B0434F6886B17BCE8BBE84ED340C7132D702A8F4FA318F756ECBD6F3:size(256),
  >>,
]

/// The trusted store as `public_key:cacerts_get/0` records, filtered again
/// whenever the store changes (`public_key:cacerts_load/1`).
pub fn cacerts() -> List(Dynamic) {
  let store = cacerts_get()
  case decode.run(persistent_get(AlbedoTrustCacerts, Nil), cached_store()) {
    Ok(#(cached, trusted)) if cached == store -> trusted
    _ -> {
      let trusted = without_blocked(store)
      let _ = persistent_put(AlbedoTrustCacerts, #(store, trusted))
      trusted
    }
  }
}

fn cached_store() -> decode.Decoder(#(List(Dynamic), List(Dynamic))) {
  use store <- decode.field(0, decode.list(decode.dynamic))
  use trusted <- decode.field(1, decode.list(decode.dynamic))
  decode.success(#(store, trusted))
}

/// `SSL_CERT_FILE` and `NIX_SSL_CERT_FILE` for the programs albedo starts,
/// so their OpenSSL (Python's ssl among them) trusts the same roots: a PEM
/// of them, or of the bundle those already name with the same roots left
/// out. Nix's OpenSSL reads `NIX_SSL_CERT_FILE` before `SSL_CERT_FILE`, and
/// a Nix install sets it in every shell, so both must name the filtered
/// bundle. Empty when it cannot be written.
pub fn environment() -> List(#(Charlist, Charlist)) {
  case cached_bundle() {
    Error(Nil) -> []
    Ok(#(path, pem)) -> {
      let written = case is_regular(path) {
        True -> True
        False -> {
          let temporary =
            path <> "." <> int.to_string(unique_integer([Positive]))
          ensure_dir(path) == ok()
          && write_file(temporary, pem) == ok()
          && rename(temporary, path) == ok()
        }
      }
      case written {
        True -> {
          let file = charlist.from_string(path)
          [
            #(charlist.from_string("SSL_CERT_FILE"), file),
            #(charlist.from_string("NIX_SSL_CERT_FILE"), file),
          ]
        }
        False -> []
      }
    }
  }
}

/// `certs` without the blocked roots. Each is a DER binary or a
/// `#cert{der, otp}` record. A certificate OTP cannot decode is dropped too:
/// nothing can tell whether it holds a blocked key, and OpenSSL might still
/// read it from the bundle.
pub fn without_blocked(certs: List(Dynamic)) -> List(Dynamic) {
  list.filter(certs, fn(cert) {
    case spki_hash(der_of(cert)) {
      Ok(hash) -> !list.contains(blocked, hash)
      Error(Nil) -> False
    }
  })
}

fn der_of(cert: Dynamic) -> Dynamic {
  case term_codec.tagged(cert) {
    Ok(#("cert", [der, _])) -> der
    _ -> cert
  }
}

/// The certificates of a PEM bundle, each block decoded on its own: one
/// block that does not decode would otherwise fail the whole bundle, and the
/// programs albedo starts would get the unfiltered file back.
pub fn certificates(pem: BitArray) -> List(BitArray) {
  let blocks =
    decode.run(
      re_run(
        pem,
        <<"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----">>,
        [Global, Dotall, Capture(First, Binary)],
      ),
      decode.at([1], decode.list(decode.list(decode.bit_array))),
    )
    |> result.unwrap([])
  list.flat_map(blocks, fn(captured) {
    list.flat_map(captured, fn(block) {
      albedo_protect.attempt(fn() { pem_decode(block) })
      |> result.unwrap([])
      |> list.filter_map(fn(entry) {
        case term_codec.tagged(entry) {
          Ok(#("Certificate", [der, encrypted])) ->
            case encrypted == atom.to_dynamic(atom.create("not_encrypted")) {
              True -> term_codec.binary(der)
              False -> Error(Nil)
            }
          _ -> Error(Nil)
        }
      })
    })
  })
}

/// The SHA-256 of a certificate's SubjectPublicKeyInfo, read with the
/// lenient decoder TLS uses, so malformed certificates are matched too.
fn spki_hash(der: Dynamic) -> Result(BitArray, Nil) {
  albedo_protect.attempt(fn() {
    use tbs <- result.try(case term_codec.tagged(pkix_decode_cert(der, Otp)) {
      Ok(#("OTPCertificate", [tbs, _, _])) -> Ok(tbs)
      _ -> Error(Nil)
    })
    // `#'OTPTBSCertificate'{}`: version, serialNumber, signature, issuer,
    // validity, subject, then subjectPublicKeyInfo.
    case term_codec.tagged(tbs) {
      Ok(#("OTPTBSCertificate", [_, _, _, _, _, _, spki, ..])) ->
        Ok(
          digest.sha256(pkix_encode(
            atom.create("OTPSubjectPublicKeyInfo"),
            spki,
            Otp,
          )),
        )
      _ -> Error(Nil)
    }
  })
  |> result.unwrap(Error(Nil))
}

fn cached_bundle() -> Result(#(String, BitArray), Nil) {
  let found = persistent_get(AlbedoTrustBundle, Nil)
  case found == dynamic.nil() {
    False -> decode.run(found, bundle_decoder()) |> result.replace_error(Nil)
    True -> {
      let made = bundle()
      let _ =
        persistent_put(AlbedoTrustBundle, case made {
          Ok(#(path, pem)) -> #(atom.create("ok"), coerce(#(path, pem)))
          Error(Nil) -> #(atom.create("none"), dynamic.nil())
        })
      made
    }
  }
}

fn bundle_decoder() -> decode.Decoder(#(String, BitArray)) {
  use tag <- decode.field(0, atom.decoder())
  case atom.to_string(tag) {
    "ok" -> {
      use path <- decode.subfield([1, 0], decode.string)
      use pem <- decode.subfield([1, 1], decode.bit_array)
      decode.success(#(path, pem))
    }
    _ -> decode.failure(#("", <<>>), "bundle")
  }
}

fn bundle() -> Result(#(String, BitArray), Nil) {
  albedo_protect.attempt(fn() {
    let ders = case given_bundle() {
      Error(Nil) ->
        list.filter_map(cacerts(), fn(cert) {
          case term_codec.tagged(cert) {
            Ok(#("cert", [der, _])) -> term_codec.binary(der)
            _ -> Error(Nil)
          }
        })
      Ok(given) ->
        case read_file(given) {
          Ok(bundle) ->
            certificates(bundle)
            |> list.map(dynamic.bit_array)
            |> without_blocked
            |> list.filter_map(term_codec.binary)
          Error(_) -> []
        }
    }
    case ders {
      [] -> Error(Nil)
      _ -> {
        let pem =
          pem_encode(
            list.map(ders, fn(der) {
              #(atom.create("Certificate"), der, atom.create("not_encrypted"))
            }),
          )
        let assert Ok(prefix) = bit_array.slice(digest.sha256(pem), 0, 8)
        let name = "ca-" <> digest.hex(prefix) <> ".pem"
        Ok(#(join([settings.home(), "cache", name]), pem))
      }
    }
  })
  |> result.unwrap(Error(Nil))
}

/// The bundle albedo's own environment names, which the programs it starts
/// would otherwise read: `SSL_CERT_FILE`, then `NIX_SSL_CERT_FILE`.
fn given_bundle() -> Result(String, Nil) {
  ["SSL_CERT_FILE", "NIX_SSL_CERT_FILE"]
  |> list.find_map(fn(name) {
    case albedo_env.get(name) {
      "" -> Error(Nil)
      file -> Ok(file)
    }
  })
}

fn ok() -> Dynamic {
  atom.to_dynamic(atom.create("ok"))
}

/// The persistent-term keys, the atoms `albedo_trust_cacerts` and
/// `albedo_trust_bundle`.
type Key {
  AlbedoTrustCacerts
  AlbedoTrustBundle
}

type Decoding {
  Otp
}

type ReOption {
  Global
  Dotall
  Capture(part: CapturePart, kind: CaptureKind)
}

type CapturePart {
  First
}

type CaptureKind {
  Binary
}

type UniqueOption {
  Positive
}

@external(erlang, "public_key", "cacerts_get")
fn cacerts_get() -> List(Dynamic)

@external(erlang, "public_key", "pkix_decode_cert")
fn pkix_decode_cert(der: Dynamic, decoding: Decoding) -> Dynamic

@external(erlang, "public_key", "pkix_encode")
fn pkix_encode(kind: Atom, value: Dynamic, decoding: Decoding) -> BitArray

@external(erlang, "public_key", "pem_decode")
fn pem_decode(pem: BitArray) -> List(Dynamic)

@external(erlang, "public_key", "pem_encode")
fn pem_encode(entries: List(#(Atom, BitArray, Atom))) -> BitArray

@external(erlang, "re", "run")
fn re_run(
  subject: BitArray,
  pattern: BitArray,
  options: List(ReOption),
) -> Dynamic

@external(erlang, "persistent_term", "get")
fn persistent_get(key: Key, default: Nil) -> Dynamic

@external(erlang, "persistent_term", "put")
fn persistent_put(key: Key, value: a) -> Dynamic

@external(erlang, "filelib", "is_regular")
fn is_regular(path: String) -> Bool

@external(erlang, "filelib", "ensure_dir")
fn ensure_dir(path: String) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file(path: String, bytes: BitArray) -> Dynamic

@external(erlang, "file", "rename")
fn rename(source: String, destination: String) -> Dynamic

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(BitArray, Dynamic)

@external(erlang, "filename", "join")
fn join(parts: List(String)) -> String

@external(erlang, "erlang", "unique_integer")
fn unique_integer(options: List(UniqueOption)) -> Int

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> Dynamic
