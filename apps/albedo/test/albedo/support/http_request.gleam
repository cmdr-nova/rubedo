//// One HTTP/1.1 request read from a loopback test peer's socket, and the
//// bytes of a response to it. The socket must be passive and in
//// `tcp.Packet(tcp.HttpBin)` mode; reading the body leaves it in raw mode.

import albedo/support/tcp
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/int
import gleam/list
import gleam/result
import gleam/string

pub type Request {
  Request(
    method: String,
    path: String,
    /// Each header by its lowercased name. A repeated header keeps its last
    /// value.
    headers: Dict(String, String),
    body: BitArray,
  )
}

/// The next request on `socket`, with each read bounded by `timeout_ms`.
/// The error is OTP's reason, or the packet that was not part of a request.
pub fn read(socket: tcp.Socket, timeout_ms: Int) -> Result(Request, Dynamic) {
  use line <- result.try(tcp.recv_packet(socket, 0, timeout_ms))
  // `{http_request, Method, {abs_path, Path}, Version}`
  use #(method, path) <- result.try(
    decode.run(line, {
      use method <- decode.field(1, name())
      use path <- decode.subfield([2, 1], decode.string)
      decode.success(#(method, path))
    })
    |> result.replace_error(line),
  )
  use headers <- result.try(headers(socket, timeout_ms, dict.new()))
  let length =
    dict.get(headers, "content-length")
    |> result.try(int.parse)
    |> result.unwrap(0)
  let _ = tcp.setopts(socket, [tcp.Packet(tcp.Raw)])
  use body <- result.map(case length {
    0 -> Ok(<<>>)
    _ -> tcp.recv(socket, length, timeout_ms)
  })
  Request(method, path, headers, body)
}

/// The body as text, or empty when it is not UTF-8.
pub fn text(request: Request) -> String {
  bit_array.to_string(request.body) |> result.unwrap("")
}

/// A response that closes the connection, with `headers` before its
/// `content-length`.
pub fn response(
  status: Int,
  headers: List(#(String, String)),
  body: BitArray,
) -> BitArray {
  let head =
    list.map(headers, fn(header) { header.0 <> ": " <> header.1 <> "\r\n" })
    |> string.concat
  bit_array.concat([
    <<"HTTP/1.1 ", int.to_string(status):utf8, " X\r\n", head:utf8>>,
    <<"connection: close\r\ncontent-length: ">>,
    <<int.to_string(bit_array.byte_size(body)):utf8, "\r\n\r\n">>,
    body,
  ])
}

fn headers(
  socket: tcp.Socket,
  timeout_ms: Int,
  seen: Dict(String, String),
) -> Result(Dict(String, String), Dynamic) {
  use packet <- result.try(tcp.recv_packet(socket, 0, timeout_ms))
  case packet == atom.to_dynamic(atom.create("http_eoh")) {
    True -> Ok(seen)
    False -> {
      // `{http_header, Index, Name, Reserved, Value}`
      use #(name, value) <- result.try(
        decode.run(packet, {
          use name <- decode.field(2, name())
          use value <- decode.field(4, decode.string)
          decode.success(#(name, value))
        })
        |> result.replace_error(packet),
      )
      headers(
        socket,
        timeout_ms,
        dict.insert(seen, string.lowercase(name), value),
      )
    }
  }
}

/// A method or header name: an atom for the ones OTP knows, else a binary.
fn name() -> decode.Decoder(String) {
  decode.one_of(atom.decoder() |> decode.map(atom.to_string), [decode.string])
}
