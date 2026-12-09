//// SOCKS5 and HTTP CONNECT negotiation on a passive socket, before any
//// origin bytes. The connector still verifies destination TLS through it.

import albedo_clock
import albedo_http/route.{type Scheme, HttpConnect, Socks5h}
import gleam/bit_array
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/charlist.{type Charlist}
import gleam/int
import gleam/list
import gleam/result
import gleam/string

pub type Socket

type Family {
  Inet
  Inet6
}

/// Ask the proxy to open a tunnel to `host:port`. socks5 resolves the host
/// here, socks5h hands the name to the proxy. Every read shares `deadline`.
pub fn negotiate(
  socket: Socket,
  scheme: Scheme,
  host: String,
  port: Int,
  deadline: Int,
) -> Result(Nil, Nil) {
  case scheme {
    HttpConnect -> {
      let authority = route.authority(host, port)
      use _ <- result.try(send(
        socket,
        "CONNECT "
          <> authority
          <> " HTTP/1.1\r\nHost: "
          <> authority
          <> "\r\n\r\n",
      ))
      use head <- result.try(connect_head(socket, <<>>, deadline))
      let status = list.first(string.split(head, "\r\n")) |> result.unwrap("")
      case string.split(status, " ") {
        ["HTTP/1." <> _, code, ..] ->
          case int.parse(code) {
            Ok(code) if code >= 200 && code < 300 -> Ok(Nil)
            _ -> Error(Nil)
          }
        _ -> Error(Nil)
      }
    }
    _ -> {
      use _ <- result.try(send(socket, <<5, 1, 0>>))
      use _ <- result.try(expect(socket, <<5, 0>>, deadline))
      use address <- result.try(address(host, scheme == Socks5h))
      use _ <- result.try(send(socket, <<5, 1, 0, address:bits, port:16>>))
      use reply <- result.try(read(socket, 4, deadline))
      use bound <- result.try(case reply {
        <<5, 0, 0, 1>> -> Ok(6)
        <<5, 0, 0, 4>> -> Ok(18)
        <<5, 0, 0, 3>> ->
          case read(socket, 1, deadline) {
            Ok(<<length>>) -> Ok(length + 2)
            _ -> Error(Nil)
          }
        _ -> Error(Nil)
      })
      read(socket, bound, deadline) |> result.replace(Nil)
    }
  }
}

fn address(host: String, remote: Bool) -> Result(BitArray, Nil) {
  let name = charlist.from_string(host)
  let bytes = bit_array.from_string(host)
  case parse_address(name), remote {
    Ok(ip), _ -> ip_bytes(ip)
    Error(_), True ->
      case bit_array.byte_size(bytes) {
        size if size > 0 && size <= 255 -> Ok(<<3, size, bytes:bits>>)
        _ -> Error(Nil)
      }
    Error(_), False ->
      getaddr(name, Inet)
      |> result.lazy_or(fn() { getaddr(name, Inet6) })
      |> result.replace_error(Nil)
      |> result.try(ip_bytes)
  }
}

fn ip_bytes(ip: Dynamic) -> Result(BitArray, Nil) {
  case tuple_to_list(ip) {
    [a, b, c, d] -> Ok(<<1, a, b, c, d>>)
    [_, _, _, _, _, _, _, _] as groups ->
      Ok(
        bit_array.concat([<<4>>, ..list.map(groups, fn(group) { <<group:16>> })]),
      )
    _ -> Error(Nil)
  }
}

// Reads until the blank line ending the proxy's response head. Nothing
// follows it before the client speaks, so no tunnel bytes are consumed.
fn connect_head(
  socket: Socket,
  buffer: BitArray,
  deadline: Int,
) -> Result(String, Nil) {
  use bytes <- result.try(read(socket, 0, deadline))
  let buffer = <<buffer:bits, bytes:bits>>
  use text <- result.try(bit_array.to_string(buffer))
  case string.contains(text, "\r\n\r\n"), bit_array.byte_size(buffer) {
    True, _ -> Ok(text)
    False, size if size < 65_536 -> connect_head(socket, buffer, deadline)
    False, _ -> Error(Nil)
  }
}

fn expect(socket: Socket, bytes: BitArray, deadline: Int) -> Result(Nil, Nil) {
  case read(socket, bit_array.byte_size(bytes), deadline) {
    Ok(reply) if reply == bytes -> Ok(Nil)
    _ -> Error(Nil)
  }
}

fn send(socket: Socket, bytes: a) -> Result(Nil, Nil) {
  use <- bool.guard(
    when: tcp_send(socket, bytes) == atom.to_dynamic(atom.create("ok")),
    return: Ok(Nil),
  )
  Error(Nil)
}

fn read(socket: Socket, count: Int, deadline: Int) -> Result(BitArray, Nil) {
  case deadline - albedo_clock.monotonic_ms() {
    left if left > 0 ->
      tcp_recv(socket, count, left) |> result.replace_error(Nil)
    _ -> Error(Nil)
  }
}

// `ok` or `{error, Reason}`.
@external(erlang, "gen_tcp", "send")
fn tcp_send(socket: Socket, bytes: a) -> Dynamic

@external(erlang, "gen_tcp", "recv")
fn tcp_recv(
  socket: Socket,
  length: Int,
  timeout: Int,
) -> Result(BitArray, Dynamic)

@external(erlang, "inet", "parse_address")
fn parse_address(host: Charlist) -> Result(Dynamic, Dynamic)

@external(erlang, "inet", "getaddr")
fn getaddr(host: Charlist, family: Family) -> Result(Dynamic, Dynamic)

@external(erlang, "erlang", "tuple_to_list")
fn tuple_to_list(tuple: Dynamic) -> List(Int)
