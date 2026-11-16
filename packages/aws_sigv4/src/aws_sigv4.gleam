//// AWS Signature Version 4 for services other than S3, from credentials the
//// caller supplies. The module reads no profile files, environment, or
//// clock: the caller passes the signing time.
////
//// ```gleam
//// let headers =
////   aws_sigv4.sign(
////     aws_sigv4.Request(
////       method: "POST",
////       host: "bedrock-runtime.us-east-1.amazonaws.com",
////       path: "/model/amazon.nova-pro-v1%3A0/converse",
////       headers: [#("content-type", "application/json")],
////       body: bit_array.from_string(body),
////     ),
////     credentials,
////     region: "us-east-1",
////     service: "bedrock",
////     at: now_in_seconds,
////   )
//// ```

import gleam/bit_array
import gleam/crypto
import gleam/int
import gleam/list
import gleam/option.{type Option}
import gleam/string

/// Long-term or temporary AWS credentials.
pub type Credentials {
  Credentials(
    access_key_id: String,
    secret_access_key: String,
    /// Temporary credentials' token, sent and signed as
    /// `x-amz-security-token`.
    session_token: Option(String),
  )
}

/// The parts of an HTTP request that the signature covers.
pub type Request {
  Request(
    method: String,
    host: String,
    /// The path exactly as it will be sent, already URI-escaped, with no query
    /// or fragment.
    path: String,
    /// More headers to sign, such as `content-type`. Names must be distinct
    /// without regard to case.
    headers: List(#(String, String)),
    body: BitArray,
  )
}

/// The names `sign` sets itself. A request header with one of these names is
/// dropped rather than signed twice.
const signer_headers = [
  "authorization",
  "host",
  "x-amz-content-sha256",
  "x-amz-date",
  "x-amz-security-token",
]

/// The headers to send with `request`, signed under `region` and `service` at
/// `seconds` after the Unix epoch, UTC.
///
/// The result lists every signed header, its name lowercased and its value
/// trimmed, sorted by name, followed by `authorization`. It adds `host`,
/// `x-amz-content-sha256`, `x-amz-date`, and, when the credentials carry one,
/// `x-amz-security-token` to the request's own headers.
///
/// Like every service except S3, the canonical request normalizes the path's
/// `.` and `..` segments and URI-encodes the path a second time, so an escaped
/// colon `%3A` is signed as `%253A`. Send `request.path` unchanged, not that
/// canonical form.
pub fn sign(
  request: Request,
  credentials: Credentials,
  region region: String,
  service service: String,
  at seconds: Int,
) -> List(#(String, String)) {
  let #(amz_datetime, date_stamp) = amz_date(seconds)
  let payload_hash = hex(crypto.hash(crypto.Sha256, request.body))
  let token = case credentials.session_token {
    option.Some(token) -> [#("x-amz-security-token", token)]
    option.None -> []
  }
  let signed =
    request.headers
    |> list.map(fn(header) {
      #(string.lowercase(header.0), canonical_value(header.1))
    })
    |> list.filter(fn(header) { !list.contains(signer_headers, header.0) })
    |> list.append([
      #("host", request.host),
      #("x-amz-content-sha256", payload_hash),
      #("x-amz-date", amz_datetime),
      ..token
    ])
    |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
  let signed_headers = string.join(list.map(signed, fn(pair) { pair.0 }), ";")
  let canonical_headers =
    signed
    |> list.map(fn(pair) { pair.0 <> ":" <> pair.1 <> "\n" })
    |> string.concat
  let canonical_request =
    request.method
    <> "\n"
    <> canonical_path(request.path)
    <> "\n\n"
    <> canonical_headers
    <> "\n"
    <> signed_headers
    <> "\n"
    <> payload_hash
  let credential_scope =
    date_stamp <> "/" <> region <> "/" <> service <> "/aws4_request"
  let string_to_sign =
    "AWS4-HMAC-SHA256\n"
    <> amz_datetime
    <> "\n"
    <> credential_scope
    <> "\n"
    <> hex(crypto.hash(crypto.Sha256, bit_array.from_string(canonical_request)))
  let signing_key =
    bit_array.from_string("AWS4" <> credentials.secret_access_key)
    |> hmac(date_stamp)
    |> hmac(region)
    |> hmac(service)
    |> hmac("aws4_request")
  let signature = hex(hmac(signing_key, string_to_sign))
  let authorization =
    "AWS4-HMAC-SHA256 Credential="
    <> credentials.access_key_id
    <> "/"
    <> credential_scope
    <> ", SignedHeaders="
    <> signed_headers
    <> ", Signature="
    <> signature
  list.append(signed, [#("authorization", authorization)])
}

/// SigV4 trims a header value and collapses its runs of spaces to one.
fn canonical_value(value: String) -> String {
  value
  |> string.trim
  |> string.split(" ")
  |> list.filter(fn(part) { part != "" })
  |> string.join(" ")
}

/// The `x-amz-date` timestamp and the scope's date stamp.
fn amz_date(seconds: Int) -> #(String, String) {
  let #(#(year, month, day), #(hour, minute, second)) = utc(seconds)
  let date = pad(year, 4) <> pad(month, 2) <> pad(day, 2)
  #(
    date <> "T" <> pad(hour, 2) <> pad(minute, 2) <> pad(second, 2) <> "Z",
    date,
  )
}

/// The proleptic Gregorian UTC date and time `seconds` after the Unix epoch,
/// by Howard Hinnant's `civil_from_days`.
fn utc(seconds: Int) -> #(#(Int, Int, Int), #(Int, Int, Int)) {
  let days = floor_divide(seconds, 86_400)
  let time = seconds - days * 86_400
  // Days since 0000-03-01, so a leap day ends its year.
  let shifted = days + 719_468
  let era = floor_divide(shifted, 146_097)
  let day_of_era = shifted - era * 146_097
  let year_of_era =
    {
      day_of_era
      - day_of_era
      / 1460
      + day_of_era
      / 36_524
      - day_of_era
      / 146_096
    }
    / 365
  let day_of_year =
    day_of_era - { 365 * year_of_era + year_of_era / 4 - year_of_era / 100 }
  let march_month = { 5 * day_of_year + 2 } / 153
  let day = day_of_year - { 153 * march_month + 2 } / 5 + 1
  let month = case march_month < 10 {
    True -> march_month + 3
    False -> march_month - 9
  }
  let year = case month <= 2 {
    True -> year_of_era + era * 400 + 1
    False -> year_of_era + era * 400
  }
  #(#(year, month, day), #(time / 3600, time % 3600 / 60, time % 60))
}

/// Division rounding towards negative infinity, for a positive divisor.
fn floor_divide(dividend: Int, divisor: Int) -> Int {
  case dividend % divisor < 0 {
    True -> dividend / divisor - 1
    False -> dividend / divisor
  }
}

/// `n` in decimal, zero-padded on the left to `width` ASCII digits.
fn pad(n: Int, width: Int) -> String {
  string.pad_start(int.to_string(n), to: width, with: "0")
}

fn hex(data: BitArray) -> String {
  bit_array.base16_encode(data) |> string.lowercase
}

fn hmac(key: BitArray, data: String) -> BitArray {
  crypto.hmac(bit_array.from_string(data), crypto.Sha256, key)
}

fn canonical_path(path: String) -> String {
  let segments =
    path
    |> string.split("/")
    |> list.fold([], fn(segments, segment) {
      case segment, segments {
        "", _ | ".", _ -> segments
        "..", [_, ..rest] -> rest
        "..", [] -> []
        _, _ -> [segment, ..segments]
      }
    })
    |> list.reverse
    |> string.join("/")
  let normalized = case string.starts_with(path, "/") {
    True -> "/" <> segments
    False -> segments
  }
  let normalized = case string.ends_with(path, "/") && normalized != "/" {
    True -> normalized <> "/"
    False -> normalized
  }
  encode_path(bit_array.from_string(normalized), [])
}

fn encode_path(bytes: BitArray, encoded: List(String)) -> String {
  case bytes {
    <<>> -> encoded |> list.reverse |> string.concat
    <<byte, rest:bytes>> -> {
      let escaped = case byte {
        byte if byte >= 65 && byte <= 90 -> ascii(byte)
        byte if byte >= 97 && byte <= 122 -> ascii(byte)
        byte if byte >= 48 && byte <= 57 -> ascii(byte)
        45 | 46 | 47 | 95 | 126 -> ascii(byte)
        _ -> "%" <> bit_array.base16_encode(<<byte>>)
      }
      encode_path(rest, [escaped, ..encoded])
    }
    _ -> panic as "canonical URI input must contain complete bytes"
  }
}

fn ascii(byte: Int) -> String {
  let assert Ok(character) = bit_array.to_string(<<byte>>)
  character
}
