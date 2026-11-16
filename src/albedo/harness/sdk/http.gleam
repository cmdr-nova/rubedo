//// Ordinary credential/service HTTP calls. Streaming stays with its protocol owner.
////
//// Direct requests go through the httpc binding in `albedo_http`, which owns
//// TLS verification and the address-family fallback. Under a proxy route they
//// go through the streaming transport instead. This module owns method
//// validation, response conversion, error text, and redirect lookups.

import albedo/harness/sdk/network_context
import albedo_clock
import albedo_http
import albedo_http/route.{Direct, Proxy}
import gleam/bit_array
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom.{type Atom}
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/string_tree
import gleam/uri

pub type Timeouts {
  Timeouts(request_ms: Int, connect_ms: Int)
}

/// GET a buffered response as `#(status, body)`, including non-2xx statuses.
/// Timeouts are milliseconds. Transport failures return an error string.
pub fn get(
  url: String,
  headers: List(#(String, String)),
  timeouts: Timeouts,
) -> Result(#(Int, BitArray), String) {
  buffered(native_get(), url, headers, no_body(), timeouts, True)
}

/// GET a buffered response without following redirects. Non-2xx statuses remain
/// responses. Timeouts are milliseconds; transport failures return error strings.
pub fn get_no_redirect(
  url: String,
  headers: List(#(String, String)),
  timeouts: Timeouts,
) -> Result(#(Int, BitArray), String) {
  buffered(native_get(), url, headers, no_body(), timeouts, False)
}

/// Serialize and POST JSON with application/json content type.
/// Return status and buffered bytes even on non-2xx responses. Transport and
/// timeout failures return errors; callers validate status and decode the body.
pub fn post_json(
  url: String,
  headers: List(#(String, String)),
  body: json.Json,
  timeouts: Timeouts,
) -> Result(#(Int, BitArray), String) {
  post_body(url, headers, "application/json", json.to_string(body), timeouts)
}

/// POST URL-encoded fields with application/x-www-form-urlencoded content
/// type. Return status and buffered bytes, including non-2xx responses.
/// Timeouts are milliseconds; transport failures return errors.
pub fn post_form(
  url: String,
  headers: List(#(String, String)),
  fields: List(#(String, String)),
  timeouts: Timeouts,
) -> Result(#(Int, BitArray), String) {
  post_body(
    url,
    headers,
    "application/x-www-form-urlencoded",
    uri.query_to_string(fields),
    timeouts,
  )
}

fn post_body(
  url: String,
  headers: List(#(String, String)),
  content_type: String,
  body: String,
  timeouts: Timeouts,
) -> Result(#(Int, BitArray), String) {
  let payload = dynamic.array([dynamic.string(content_type), to_dynamic(body)])
  buffered(atom.create("post"), url, headers, payload, timeouts, True)
}

/// GET a buffered response as `#(status, headers, body)`, including non-2xx
/// statuses. Timeout and transport failures return errors.
pub fn get_with_headers(
  url: String,
  headers: List(#(String, String)),
  timeouts: Timeouts,
) -> Result(#(Int, List(#(String, String)), BitArray), String) {
  case
    native_request(
      native_get(),
      url,
      headers,
      no_body(),
      timeouts.request_ms,
      timeouts.connect_ms,
      True,
    )
  {
    Ok(response) -> Ok(response)
    Error(reason) -> Error(unreachable(reason))
  }
}

/// A buffered response without its headers, or the transport failure as
/// `could not reach endpoint: REASON`.
fn buffered(
  method: Atom,
  url: String,
  headers: List(#(String, String)),
  body: Dynamic,
  timeouts: Timeouts,
  redirect: Bool,
) -> Result(#(Int, BitArray), String) {
  case
    native_request(
      method,
      url,
      headers,
      body,
      timeouts.request_ms,
      timeouts.connect_ms,
      redirect,
    )
  {
    Ok(#(status, _, body)) -> Ok(#(status, body))
    Error(reason) -> Error(unreachable(reason))
  }
}

fn unreachable(reason: Dynamic) -> String {
  iolist_to_binary(
    format(charlist.from_string("could not reach endpoint: ~p"), [reason]),
  )
}

/// A payload carries its content type separately from the request headers.
pub type Body {
  Body(content_type: String, bytes: BitArray)
}

pub type Response {
  Response(status: Int, headers: List(#(String, String)), body: BitArray)
}

/// Whether `request` sends `method`, compared without case: GET, HEAD, POST,
/// PUT, PATCH, DELETE, OPTIONS, or TRACE.
pub fn supported_method(method: String) -> Bool {
  case native_method(method) {
    Ok(_) -> True
    Error(Nil) -> False
  }
}

fn native_method(method: String) -> Result(Atom, Nil) {
  let method = string.lowercase(method)
  case
    list.contains(
      ["get", "head", "post", "put", "patch", "delete", "options", "trace"],
      method,
    )
  {
    True -> Ok(atom.create(method))
    False -> Error(Nil)
  }
}

/// Make an ordinary HTTP request. Non-success statuses remain responses.
/// Transport errors contain the native detail, formatted without line wrapping.
pub fn request(
  method: String,
  url: String,
  headers: List(#(String, String)),
  body: Option(Body),
  timeouts: Timeouts,
) -> Result(Response, String) {
  case native_method(method) {
    Error(Nil) -> Error("unsupported HTTP method")
    Ok(method) -> {
      // No body stays distinct from an empty payload.
      let payload = case body {
        None -> no_body()
        Some(Body(content_type, bytes)) ->
          dynamic.array([dynamic.string(content_type), dynamic.bit_array(bytes)])
      }
      case
        native_request(
          method,
          url,
          headers,
          payload,
          timeouts.request_ms,
          timeouts.connect_ms,
          True,
        )
      {
        Ok(#(status, headers, body)) -> Ok(Response(status, headers, body))
        Error(reason) ->
          Error(
            characters_to_binary(format(charlist.from_string("~0p"), [reason])),
          )
      }
    }
  }
}

/// Format a failed status with at most the first 2 KiB of response bytes.
/// The bytes are kept as received, so a cut can end inside a character.
pub fn failure(what: String, status: Int, body: BitArray) -> String {
  let size = bit_array.byte_size(body)
  let prefix = case bit_array.slice(body, 0, int.min(size, 2048)) {
    Ok(prefix) -> prefix
    Error(Nil) -> body
  }
  bit_array.concat([
    bit_array.from_string(what <> " failed (" <> int.to_string(status) <> "): "),
    prefix,
  ])
  |> unchecked_text
}

/// Resolve redirect locations concurrently, retaining URLs that fail or time out.
/// Each URL is asked once with HEAD and not followed. A lookup still running
/// a second after `timeout_ms` is killed.
pub fn locations(urls: List(String), timeout_ms: Int) -> List(String) {
  let deadline = albedo_clock.monotonic_ms() + timeout_ms + 1000
  urls
  |> list.map(fn(url) {
    let reply = process.new_subject()
    let asker =
      process.spawn_unlinked(
        network_context.carried(fn() {
          process.send(reply, location(url, timeout_ms))
        }),
      )
    #(url, asker, reply)
  })
  |> list.map(fn(ask) {
    let #(url, asker, reply) = ask
    case
      process.receive(reply, int.max(0, deadline - albedo_clock.monotonic_ms()))
    {
      Ok(Ok(location)) -> location
      Ok(Error(Nil)) -> url
      Error(Nil) -> {
        process.kill(asker)
        url
      }
    }
  })
}

/// Where `url` redirects to, when it answers a 3xx with a location.
fn location(url: String, timeout_ms: Int) -> Result(String, Nil) {
  case
    native_request(
      atom.create("head"),
      url,
      [],
      no_body(),
      timeout_ms,
      timeout_ms,
      False,
    )
  {
    Ok(#(status, headers, _)) if status >= 300 && status < 400 ->
      list.key_find(headers, "location")
    _ -> Error(Nil)
  }
}

fn text_headers(
  headers: List(#(Charlist, Charlist)),
) -> List(#(String, String)) {
  list.map(headers, fn(header) {
    #(
      characters_to_binary(to_dynamic(header.0)),
      characters_to_binary(to_dynamic(header.1)),
    )
  })
}

fn native_get() -> Atom {
  atom.create("get")
}

/// The binding's `none`, a request without a body.
fn no_body() -> Dynamic {
  atom.to_dynamic(atom.create("none"))
}

fn native_request(
  method: Atom,
  url: String,
  headers: List(#(String, String)),
  body: Dynamic,
  timeout: Int,
  connect: Int,
  redirect: Bool,
) -> Result(#(Int, List(#(String, String)), BitArray), Dynamic) {
  case network_context.current() {
    Direct ->
      httpc_request(method, url, headers, body, timeout, connect, redirect)
      |> result.map(fn(response) {
        #(response.0, text_headers(response.1), response.2)
      })
    Proxy(..) -> {
      let deadline = albedo_clock.monotonic_ms() + timeout
      let redirects = case redirect {
        True -> 5
        False -> 0
      }
      routed(method, url, headers, body, deadline, redirects)
      |> result.map_error(to_dynamic)
    }
  }
}

// One deadline covers connecting and the whole response. Redirects are
// followed for GET and HEAD only; credentials stay with their origin, and an
// HTTPS request never continues over plain HTTP.
fn routed(
  method: Atom,
  url: String,
  headers: List(#(String, String)),
  body: Dynamic,
  deadline: Int,
  redirects: Int,
) -> Result(#(Int, List(#(String, String)), BitArray), albedo_http.Error) {
  let name = string.uppercase(atom.to_string(method))
  let #(sent, bytes) = case body == no_body() {
    True -> #(headers, <<>>)
    False -> {
      let #(kind, bytes): #(String, BitArray) = coerce(body)
      #([#("content-type", kind), ..headers], bytes)
    }
  }
  let left = deadline - albedo_clock.monotonic_ms()
  use <- bool.guard(left <= 0, Error(albedo_http.TimedOut))
  use connection <- result.try(albedo_http.open_method(
    network_context.connection_options(),
    name,
    url,
    sent,
    string_tree.from_string(unchecked_text(bytes)),
    left,
  ))
  let response = receive(connection, name == "HEAD", deadline, 0, [], [])
  albedo_http.close(connection)
  use #(status, received, _) as response <- result.try(response)
  let target = {
    use location <- result.try(list.key_find(received, "location"))
    use base <- result.try(uri.parse(url))
    use relative <- result.try(uri.parse(location))
    use target <- result.try(uri.merge(base, relative))
    case base.scheme == Some("https") && target.scheme != Some("https") {
      True -> Error(Nil)
      False -> Ok(#(base, uri.Uri(..target, fragment: None)))
    }
  }
  case
    redirects > 0 && list.contains([301, 302, 303, 307, 308], status),
    target
  {
    True, Ok(#(base, target)) if name == "GET" || name == "HEAD" -> {
      let same =
        base.scheme == target.scheme
        && base.host == target.host
        && base.port == target.port
      let headers =
        list.filter(headers, fn(header) {
          let header = string.lowercase(header.0)
          header != "host"
          && { same || !list.contains(["authorization", "cookie"], header) }
        })
      let url = uri.to_string(target)
      routed(method, url, headers, body, deadline, redirects - 1)
    }
    _, _ -> Ok(response)
  }
}

fn receive(
  connection: albedo_http.Connection,
  head: Bool,
  deadline: Int,
  status: Int,
  headers: List(#(String, String)),
  chunks: List(BitArray),
) -> Result(#(Int, List(#(String, String)), BitArray), albedo_http.Error) {
  case albedo_http.receive_until(connection, deadline) {
    Ok(albedo_http.Headers(status, headers, final)) if final || head ->
      Ok(#(status, headers, <<>>))
    Ok(albedo_http.Headers(status, headers, _)) ->
      receive(connection, head, deadline, status, headers, chunks)
    Ok(albedo_http.Data(bytes, False)) ->
      receive(connection, head, deadline, status, headers, [bytes, ..chunks])
    Ok(albedo_http.Data(bytes, True)) ->
      Ok(#(status, headers, bit_array.concat(list.reverse([bytes, ..chunks]))))
    Error(error) -> Error(error)
  }
}

/// `body` is `none` or `{ContentType, Payload}`. Headers in the response are
/// httpc's character lists.
@external(erlang, "albedo_httpc", "request")
fn httpc_request(
  method: Atom,
  url: String,
  headers: List(#(String, String)),
  body: Dynamic,
  timeout: Int,
  connect: Int,
  redirect: Bool,
) -> Result(#(Int, List(#(Charlist, Charlist)), BitArray), Dynamic)

@external(erlang, "io_lib", "format")
fn format(format: Charlist, arguments: List(Dynamic)) -> Dynamic

@external(erlang, "erlang", "iolist_to_binary")
fn iolist_to_binary(data: Dynamic) -> String

@external(erlang, "unicode", "characters_to_binary")
fn characters_to_binary(data: Dynamic) -> String

@external(erlang, "gleam_stdlib", "identity")
fn unchecked_text(bytes: BitArray) -> String

@external(erlang, "gleam_stdlib", "identity")
fn to_dynamic(value: a) -> Dynamic

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b
