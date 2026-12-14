//// Buffered HTTP requests: the whole response is read into memory before it
//// is returned. Use `albedo_http.open` to stream one instead.
////
//// `send` takes the same `albedo_http.Options` as the streaming client. A
//// direct route with no admission check goes through OTP's httpc, with IPv6
//// tried before IPv4: httpc reaches a host over IPv4 only unless told
//// otherwise, so a name that resolves to IPv6 alone would fail with
//// `nxdomain`. Every such request reads `trust` and verifies any HTTPS hop
//// against it, including a redirect from plain HTTP, with SNI from an HTTPS
//// URL. A proxy route, or a request with a `guard`, goes through the
//// streaming client instead, under one deadline for connecting and the whole
//// response.
////
//// Redirects are followed when asked: by httpc on a direct route, and on a
//// proxy route for GET and HEAD only, at most five times, keeping
//// credentials with their origin and never continuing an HTTPS request over
//// plain HTTP.

import albedo_bytes/term
import albedo_bytes/text
import albedo_clock
import albedo_http.{type Options}
import albedo_http/internal/otp
import albedo_http/route.{Direct}
import albedo_http/tls
import albedo_protect
import gleam/bit_array
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/string_tree
import gleam/uri

pub type Timeouts {
  /// `request_ms` bounds the whole exchange and `connect_ms` connecting.
  Timeouts(request_ms: Int, connect_ms: Int)
}

/// A request payload, which carries its content type apart from the headers.
pub type Body {
  Body(content_type: String, bytes: BitArray)
}

/// Any status, including a failure status, with its headers and whole body.
pub type Response {
  Response(status: Int, headers: List(#(String, String)), body: BitArray)
}

pub type Error {
  /// The method is not GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS or TRACE.
  UnsupportedMethod
  /// httpc's reason for a failed direct request, such as `timeout` or
  /// `{failed_connect, ...}`.
  Httpc(reason: Dynamic)
  /// The streaming client's error for a routed or guarded request.
  Stream(albedo_http.Error)
  /// `send_fresh`'s answer was longer than its bound.
  TooLarge
}

/// The error's term printed on one line, as `io_lib`'s `~0p` prints it.
pub fn describe(error: Error) -> String {
  let term = case error {
    UnsupportedMethod -> term.to_dynamic(UnsupportedMethod)
    Httpc(reason) -> reason
    Stream(error) -> term.to_dynamic(error)
    TooLarge -> term.to_dynamic(TooLarge)
  }
  text.to_string(format(charlist.from_string("~0p"), [term]))
  |> result.lazy_unwrap(fn() { albedo_protect.describe(term) })
}

/// Whether `send` accepts `method`, compared without case.
pub fn supported_method(method: String) -> Bool {
  result.is_ok(native_method(method))
}

/// Send one request and read its whole response. No body is distinct from an
/// empty one: `None` sends no content type.
pub fn send(
  options: Options,
  method: String,
  url: String,
  headers: List(#(String, String)),
  body: Option(Body),
  timeouts: Timeouts,
  follow_redirects follow: Bool,
) -> Result(Response, Error) {
  use method <- result.try(
    native_method(method) |> result.replace_error(UnsupportedMethod),
  )
  case options.route, options.guard {
    Direct, None ->
      direct(options, method, url, headers, body, timeouts, follow)
      |> result.map_error(Httpc)
    _, _ -> {
      let deadline = albedo_clock.monotonic_ms() + timeouts.request_ms
      let redirects = case follow {
        True -> 5
        False -> 0
      }
      routed(
        options,
        method,
        url,
        headers,
        body,
        deadline,
        #(redirects, fn(_) { True }),
      )
      |> result.map_error(Stream)
    }
  }
}

/// One request on a connection of its own (`albedo_http.open_fresh`), on
/// any route: never pooled, never sent twice, no redirect followed, under
/// one deadline. The body may be at most `max_body` bytes: a longer
/// `Content-Length` fails before any body byte is read, and any other body
/// as soon as the bytes read pass the bound, closing the connection.
pub fn send_fresh(
  options: Options,
  method: String,
  url: String,
  headers: List(#(String, String)),
  body: Option(Body),
  timeout_ms: Int,
  max_body: Int,
) -> Result(Response, Error) {
  use method <- result.try(
    native_method(method) |> result.replace_error(UnsupportedMethod),
  )
  let name = method_name(method)
  let #(sent, bytes) = with_content_type(headers, body)
  let deadline = albedo_clock.monotonic_ms() + timeout_ms
  use connection <- result.try(
    albedo_http.open_fresh(
      options,
      name,
      url,
      sent,
      string_tree.from_string(unchecked_text(bytes)),
      timeout_ms,
    )
    |> result.map_error(Stream),
  )
  let response =
    bounded(connection, name == "HEAD", deadline, max_body, 0, [], 0, [])
  albedo_http.close(connection)
  response
}

// `receive` with a running count of the body's bytes.
fn bounded(
  connection: albedo_http.Connection,
  head: Bool,
  deadline: Int,
  max_body: Int,
  status: Int,
  headers: List(#(String, String)),
  size: Int,
  chunks: List(BitArray),
) -> Result(Response, Error) {
  let more = fn(status, headers, size, chunks) {
    bounded(connection, head, deadline, max_body, status, headers, size, chunks)
  }
  case albedo_http.receive_until(connection, deadline) {
    Ok(albedo_http.Headers(status, headers, final)) if final || head ->
      Ok(Response(status, headers, <<>>))
    Ok(albedo_http.Headers(status, headers, _)) ->
      case declared(headers) {
        Ok(length) if length > max_body -> Error(TooLarge)
        _ -> more(status, headers, 0, chunks)
      }
    Ok(albedo_http.Data(bytes, final)) -> {
      let size = size + bit_array.byte_size(bytes)
      case size > max_body, final {
        True, _ -> Error(TooLarge)
        False, False -> more(status, headers, size, [bytes, ..chunks])
        False, True ->
          Ok(Response(
            status,
            headers,
            bit_array.concat(list.reverse([bytes, ..chunks])),
          ))
      }
    }
    Error(error) -> Error(Stream(error))
  }
}

/// The length a response's `Content-Length` declares.
fn declared(headers: List(#(String, String))) -> Result(Int, Nil) {
  list.key_find(headers, "content-length")
  |> result.try(fn(value) { int.parse(string.trim(value)) })
}

/// GET over the validated redirect path even for direct connections.
pub fn get_validated(
  options: Options,
  url: String,
  headers: List(#(String, String)),
  timeout_ms: Int,
  allow_redirect: fn(String) -> Bool,
) -> Result(Response, Error) {
  let deadline = albedo_clock.monotonic_ms() + timeout_ms
  routed(options, Get, url, headers, None, deadline, #(5, allow_redirect))
  |> result.map_error(Stream)
}

/// Where each URL redirects to, asked concurrently with one HEAD that is
/// not followed. A URL that does not answer a 3xx with a location, fails,
/// or is still being asked a second after `timeout_ms` stays as it was; a
/// lookup still running then is killed.
pub fn locations(
  options: Options,
  urls: List(String),
  timeout_ms: Int,
) -> List(String) {
  let deadline = albedo_clock.monotonic_ms() + timeout_ms + 1000
  urls
  |> list.map(fn(url) {
    let reply = process.new_subject()
    let asker =
      process.spawn_unlinked(fn() {
        process.send(reply, location(options, url, timeout_ms))
      })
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

fn location(
  options: Options,
  url: String,
  timeout_ms: Int,
) -> Result(String, Nil) {
  case
    send(
      options,
      "HEAD",
      url,
      [],
      None,
      Timeouts(timeout_ms, timeout_ms),
      follow_redirects: False,
    )
  {
    Ok(Response(status, headers, _)) if status >= 300 && status < 400 ->
      list.key_find(headers, "location")
    _ -> Error(Nil)
  }
}

type Method {
  Get
  Head
  Post
  Put
  Patch
  Delete
  Options
  Trace
}

fn native_method(method: String) -> Result(Method, Nil) {
  case string.lowercase(method) {
    "get" -> Ok(Get)
    "head" -> Ok(Head)
    "post" -> Ok(Post)
    "put" -> Ok(Put)
    "patch" -> Ok(Patch)
    "delete" -> Ok(Delete)
    "options" -> Ok(Options)
    "trace" -> Ok(Trace)
    _ -> Error(Nil)
  }
}

fn method_name(method: Method) -> String {
  case method {
    Get -> "GET"
    Head -> "HEAD"
    Post -> "POST"
    Put -> "PUT"
    Patch -> "PATCH"
    Delete -> "DELETE"
    Options -> "OPTIONS"
    Trace -> "TRACE"
  }
}

// ---- direct, through httpc -------------------------------------------------

fn direct(
  options: Options,
  method: Method,
  url: String,
  headers: List(#(String, String)),
  body: Option(Body),
  timeouts: Timeouts,
  follow: Bool,
) -> Result(Response, Dynamic) {
  let target = charlist.from_string(url)
  let headers =
    list.map(headers, fn(header) {
      #(charlist.from_string(header.0), charlist.from_string(header.1))
    })
  let request = case body {
    None -> term.to_dynamic(#(target, headers))
    Some(Body(content_type, bytes)) ->
      term.to_dynamic(#(
        target,
        headers,
        charlist.from_string(content_type),
        bytes,
      ))
  }
  let redirect = case follow {
    True -> []
    False -> [Autoredirect(False)]
  }
  // httpc reads OTP's store for any request without TLS options, so a plain
  // HTTP request that redirects to HTTPS gets them too.
  let name = case uri.parse(url) {
    Ok(uri.Uri(scheme: Some("https"), host: Some(host), ..)) -> [
      ServerNameIndication(charlist.from_string(host)),
    ]
    _ -> []
  }
  let transport = [
    Ssl([
      Verify(otp.VerifyPeer),
      Cacerts(tls.roots(options.trust)),
      Depth(5),
      CustomizeHostnameCheck([
        MatchFun(otp.pkix_verify_hostname_match_fun(otp.Https)),
      ]),
      ..name
    ]),
  ]
  let http_options =
    list.flatten([
      [Timeout(timeouts.request_ms), ConnectTimeout(timeouts.connect_ms)],
      redirect,
      transport,
    ])
  use #(#(_, status, _), headers, body) <- result.map(exchange(
    method,
    request,
    http_options,
  ))
  Response(
    status,
    list.map(headers, fn(header) {
      #(charlist.to_string(header.0), charlist.to_string(header.1))
    }),
    body,
  )
}

/// Every call into httpc, which starts inets and ssl and sets httpc's
/// address family first.
fn exchange(
  method: Method,
  request: Dynamic,
  options: List(HttpOption),
) -> Result(
  #(#(Dynamic, Int, Dynamic), List(#(Charlist, Charlist)), BitArray),
  Dynamic,
) {
  let _inets_started = otp.ensure_all_started(otp.Inets)
  let _ssl_started = otp.ensure_all_started(otp.Ssl)
  let _options_set = set_options([Ipfamily(Inet6fb4)])
  httpc_request(method, request, options, [BodyFormat(Binary)])
}

/// httpc's `HttpOptions`, which these constructors spell as Erlang tuples.
type HttpOption {
  Timeout(Int)
  ConnectTimeout(Int)
  Autoredirect(Bool)
  Ssl(List(SslOption))
}

/// The `ssl` client options a direct HTTPS request verifies its server with.
type SslOption {
  Verify(otp.Verification)
  Cacerts(List(Dynamic))
  Depth(Int)
  ServerNameIndication(Charlist)
  CustomizeHostnameCheck(List(HostnameCheck))
}

type HostnameCheck {
  MatchFun(Dynamic)
}

/// httpc's request `Options`: the body as a binary.
type RequestOption {
  BodyFormat(BodyFormat)
}

type BodyFormat {
  Binary
}

/// httpc's profile options.
type ClientOption {
  Ipfamily(Family)
}

/// IPv6 first, IPv4 when that fails.
type Family {
  Inet6fb4
}

// ---- routed, through the streaming client ----------------------------------

// One deadline covers connecting and the whole response.
fn routed(
  options: Options,
  method: Method,
  url: String,
  headers: List(#(String, String)),
  body: Option(Body),
  deadline: Int,
  redirect_policy: #(Int, fn(String) -> Bool),
) -> Result(Response, albedo_http.Error) {
  let #(redirects, allowed) = redirect_policy
  let name = method_name(method)
  let #(sent, bytes) = with_content_type(headers, body)
  let left = deadline - albedo_clock.monotonic_ms()
  use <- bool.guard(left <= 0, Error(albedo_http.TimedOut))
  use connection <- result.try(albedo_http.open_method(
    options,
    name,
    url,
    sent,
    string_tree.from_string(unchecked_text(bytes)),
    left,
  ))
  let response = receive(connection, name == "HEAD", deadline, 0, [], [])
  albedo_http.close(connection)
  use response <- result.try(response)
  let target = allowed_redirect(response, url, allowed)
  case
    redirects > 0 && list.contains([301, 302, 303, 307, 308], response.status),
    target
  {
    True, Ok(#(base, target)) if name == "GET" || name == "HEAD" -> {
      let headers = redirect_headers(headers, base, target)
      let url = uri.to_string(target)
      routed(options, method, url, headers, body, deadline, #(
        redirects - 1,
        allowed,
      ))
    }
    _, _ -> Ok(response)
  }
}

/// The headers with the body's content type, and the body's bytes.
fn with_content_type(
  headers: List(#(String, String)),
  body: Option(Body),
) -> #(List(#(String, String)), BitArray) {
  case body {
    None -> #(headers, <<>>)
    Some(Body(content_type, bytes)) -> #(
      [#("content-type", content_type), ..headers],
      bytes,
    )
  }
}

fn allowed_redirect(
  response: Response,
  url: String,
  allowed: fn(String) -> Bool,
) -> Result(#(uri.Uri, uri.Uri), Nil) {
  use location <- result.try(list.key_find(response.headers, "location"))
  use base <- result.try(uri.parse(url))
  use target <- result.try(redirect_target(base, location))
  case allowed(uri.to_string(target)) {
    True -> Ok(#(base, target))
    False -> Error(Nil)
  }
}

fn redirect_headers(
  headers: List(#(String, String)),
  base: uri.Uri,
  target: uri.Uri,
) -> List(#(String, String)) {
  let same =
    base.scheme == target.scheme
    && base.host == target.host
    && base.port == target.port
  list.filter(headers, fn(header) {
    let header = string.lowercase(header.0)
    header != "host"
    && { same || !list.contains(["authorization", "cookie"], header) }
  })
}

/// Resolve a redirect location without allowing a TLS downgrade.
pub fn redirect_target(
  base: uri.Uri,
  location: String,
) -> Result(uri.Uri, Nil) {
  use relative <- result.try(uri.parse(location))
  use target <- result.try(uri.merge(base, relative))
  case base.scheme == Some("https") && target.scheme != Some("https") {
    True -> Error(Nil)
    False -> Ok(uri.Uri(..target, fragment: None))
  }
}

fn receive(
  connection: albedo_http.Connection,
  head: Bool,
  deadline: Int,
  status: Int,
  headers: List(#(String, String)),
  chunks: List(BitArray),
) -> Result(Response, albedo_http.Error) {
  case albedo_http.receive_until(connection, deadline) {
    Ok(albedo_http.Headers(status, headers, final)) if final || head ->
      Ok(Response(status, headers, <<>>))
    Ok(albedo_http.Headers(status, headers, _)) ->
      receive(connection, head, deadline, status, headers, chunks)
    Ok(albedo_http.Data(bytes, False)) ->
      receive(connection, head, deadline, status, headers, [bytes, ..chunks])
    Ok(albedo_http.Data(bytes, True)) ->
      Ok(Response(
        status,
        headers,
        bit_array.concat(list.reverse([bytes, ..chunks])),
      ))
    Error(error) -> Error(error)
  }
}

@external(erlang, "httpc", "set_options")
fn set_options(options: List(ClientOption)) -> Dynamic

@external(erlang, "httpc", "request")
fn httpc_request(
  method: Method,
  request: Dynamic,
  http_options: List(HttpOption),
  options: List(RequestOption),
) -> Result(
  #(#(Dynamic, Int, Dynamic), List(#(Charlist, Charlist)), BitArray),
  Dynamic,
)

@external(erlang, "io_lib", "format")
fn format(format: Charlist, arguments: List(Dynamic)) -> Dynamic

// A request body is bytes; the streaming client writes a string tree as
// iodata, so any bytes pass through unchanged.
@external(erlang, "gleam_stdlib", "identity")
fn unchecked_text(bytes: BitArray) -> String
