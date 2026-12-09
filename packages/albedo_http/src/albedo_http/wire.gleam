//// Pure HTTP/1.1 wire helpers: field-name token validation, URL parsing,
//// request head formatting, response head classification, and deadline waits.

import albedo_http/connect.{type Transport, Tcp, Tls}
import albedo_http/framing.{type Framing}
import gleam/bit_array
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/string_tree.{type StringTree}
import gleam/uri

/// Validated transport, host, port, and request-target from an HTTP(S) URL.
@internal
pub type ParsedUrl {
  ParsedUrl(transport: Transport, host: String, port: Int, target: String)
}

/// Whether `name` is a nonempty RFC 9110 HTTP field-name token.
@internal
pub fn is_field_name(name: String) -> Bool {
  name != "" && token(bit_array.from_string(name))
}

// HTTP field names use the ASCII token alphabet.
fn token(name: BitArray) -> Bool {
  case name {
    <<>> -> True
    <<byte, rest:bytes>> -> is_token_byte(byte) && token(rest)
    _ -> False
  }
}

fn is_token_byte(byte: Int) -> Bool {
  is_ascii_alnum(byte) || is_token_symbol(byte)
}

fn is_ascii_alnum(byte: Int) -> Bool {
  in_range(byte, 0x61, 0x7A)
  || in_range(byte, 0x41, 0x5A)
  || in_range(byte, 0x30, 0x39)
}

fn in_range(byte: Int, low: Int, high: Int) -> Bool {
  byte >= low && byte <= high
}

fn is_token_symbol(byte: Int) -> Bool {
  case byte {
    0x21
    | 0x23
    | 0x24
    | 0x25
    | 0x26
    | 0x27
    | 0x2A
    | 0x2B
    | 0x2D
    | 0x2E
    | 0x5E
    | 0x5F
    | 0x60
    | 0x7C
    | 0x7E -> True
    _ -> False
  }
}

/// Parses an HTTP or HTTPS URL without userinfo or fragment into its
/// transport, host, port, and request target.
@internal
pub fn parse_url(url: String) -> Result(ParsedUrl, Nil) {
  use parsed <- result.try(uri.parse(url))
  let transport = case parsed.scheme {
    Some("https") -> Ok(#(Tls, 443))
    Some("http") -> Ok(#(Tcp, 80))
    _ -> Error(Nil)
  }
  let host = case parsed.host {
    Some("") | None -> Error(Nil)
    Some(host) -> Ok(host)
  }
  let forbidden =
    option.is_some(parsed.userinfo) || option.is_some(parsed.fragment)
  case transport, host, forbidden {
    Ok(#(transport, default)), Ok(host), False -> {
      let port = case parsed.port {
        None -> Ok(default)
        Some(port) if port > 0 && port <= 65_535 -> Ok(port)
        Some(_) -> Error(Nil)
      }
      use port <- result.map(port)
      ParsedUrl(
        transport:,
        host:,
        port:,
        target: request_target(parsed.path, parsed.query),
      )
    }
    _, _, _ -> Error(Nil)
  }
}

fn request_target(path: String, query: Option(String)) -> String {
  let path = case path {
    "" -> "/"
    path -> path
  }
  case query {
    Some(query) -> path <> "?" <> query
    None -> path
  }
}

/// Formats an HTTP/1.1 request head, preserving caller-supplied Host headers.
@internal
pub fn request_head(
  method: String,
  target: String,
  transport: Transport,
  host: String,
  port: Int,
  headers: List(#(String, String)),
  length: Int,
) -> StringTree {
  // A caller that signs its host header (Bedrock's SigV4) sends its own.
  let signed =
    list.any(headers, fn(header) { string.lowercase(header.0) == "host" })
  let head = string_tree.from_strings([method, " ", target, " HTTP/1.1\r\n"])
  let head = case signed {
    True -> head
    False ->
      string_tree.append_tree(
        head,
        string_tree.from_strings([
          "host: ",
          host_header(transport, host, port),
          "\r\n",
        ]),
      )
  }
  let head = case method {
    "GET" -> head
    _ ->
      string_tree.append_tree(
        head,
        string_tree.from_strings([
          "content-length: ",
          int.to_string(length),
          "\r\n",
        ]),
      )
  }
  list.fold(headers, head, fn(head, header) {
    string_tree.append_tree(
      head,
      string_tree.from_strings([header.0, ": ", header.1, "\r\n"]),
    )
  })
  |> string_tree.append("\r\n")
}

fn host_header(transport: Transport, host: String, port: Int) -> String {
  let name = case contains_byte(bit_array.from_string(host), 0x3A) {
    True -> "[" <> host <> "]"
    False -> host
  }
  case transport, port {
    Tcp, 80 | Tls, 443 -> name
    _, port -> name <> ":" <> int.to_string(port)
  }
}

fn contains_byte(bytes: BitArray, target: Int) -> Bool {
  case bytes {
    <<byte, rest:bytes>> -> byte == target || contains_byte(rest, target)
    _ -> False
  }
}

/// Whether `status` is a non-switching 1xx interim response.
@internal
pub fn is_interim_status(status: Int) -> Bool {
  status >= 100 && status < 200 && status != 101
}

/// Whether a response with `version`, `frame`, and `headers` leaves the
/// HTTP/1.1 connection reusable for the pool.
@internal
pub fn is_reusable(
  version: #(Int, Int),
  frame: Framing,
  headers: List(#(String, String)),
) -> Bool {
  version == #(1, 1) && frame != framing.Close && !framing.closing(headers)
}

/// The socket wait budget bounded by an optional absolute deadline, or
/// `Error(Nil)` when the deadline has already passed.
@internal
pub fn effective_wait(
  deadline: Option(Int),
  now: Int,
  wait: Option(Int),
) -> Result(Option(Int), Nil) {
  case deadline {
    None -> Ok(wait)
    Some(limit) -> {
      let remaining = limit - now
      case remaining <= 0, wait {
        True, _ -> Error(Nil)
        False, Some(ms) -> Ok(Some(int.min(ms, remaining)))
        False, None -> Ok(Some(remaining))
      }
    }
  }
}
