//// A host that publishes one address family, or a network that resolves
//// one, must still connect. Name resolution is outside the client's
//// control, so this registers names with only an IPv4 or IPv6 address and
//// checks that the client reaches the host over whichever family answers,
//// even when the other refuses. The buffered client's httpc route is
//// checked the same way.

import albedo_clock
import albedo_http
import albedo_http/buffered
import albedo_http/loopback.{type Socket}
import albedo_http/tls
import albedo_protect
import gleam/bit_array
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/charlist
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/string_tree

/// Successful loopback handshakes can include cold OTP module loads under
/// CI contention.
const tls_setup_ms = 10_000

/// The longest wait for an event a test expects.
const event_ms = 10_000

type Family {
  V4
  V6
}

pub fn only_ipv6_name_connects_test() -> Nil {
  use port <- with_listener(V6)
  use <- with_hosts([#(V6, "v6-only.dual-stack.test")])
  assert fetch("v6-only.dual-stack.test", port) == Ok(Nil)
}

pub fn only_ipv4_name_connects_test() -> Nil {
  use port <- with_listener(V4)
  use <- with_hosts([#(V4, "v4-only.dual-stack.test")])
  assert fetch("v4-only.dual-stack.test", port) == Ok(Nil)
}

pub fn refusing_family_does_not_block_the_other_test() -> Nil {
  // Both families resolve; only IPv6 listens on the port, so IPv4 is
  // refused.
  use port <- with_listener(V6)
  use <- with_hosts([
    #(V4, "both.dual-stack.test"),
    #(V6, "both.dual-stack.test"),
  ])
  assert fetch("both.dual-stack.test", port) == Ok(Nil)
}

/// A name that answers on both families is dialed on one, and on the other
/// only once the first is slow or has failed. Dialed on both at once, the
/// server saw a second connection beside most requests, opened and closed
/// without a byte.
pub fn a_name_answering_on_both_families_sees_one_connection_test() -> Nil {
  use port, quiet <- with_both_listeners()
  use <- with_hosts([
    #(V4, "answers.dual-stack.test"),
    #(V6, "answers.dual-stack.test"),
  ])
  assert fetch("answers.dual-stack.test", port) == Ok(Nil)
  assert process.receive(quiet, 500) == Error(Nil)
}

/// A first family that accepts nothing must not hold the request for the
/// whole budget: the other is dialed after the stagger.
pub fn a_silent_family_is_overtaken_by_the_other_test() -> Nil {
  use port <- with_listener(V6)
  // 192.0.2.1 is reserved for documentation: nothing answers there.
  use <- with_host_addresses([
    #(loopback.dynamic_of(#(192, 0, 2, 1)), "silent.dual-stack.test"),
    #(loopback.v6(), "silent.dual-stack.test"),
  ])
  let started = albedo_clock.monotonic_ms()
  assert fetch("silent.dual-stack.test", port) == Ok(Nil)
  assert albedo_clock.monotonic_ms() - started < event_ms / 2
}

pub fn unresolvable_name_reports_the_failure_test() -> Nil {
  let assert Error(albedo_http.TransportError("connection failed: nxdomain")) =
    open(None, "http://missing.dual-stack.test/", event_ms)
  Nil
}

pub fn refused_connection_reports_refusal_not_a_missing_family_test() -> Nil {
  use <- with_hosts([#(V4, "closed.dual-stack.test")])
  let assert Error(albedo_http.TransportError("connection failed: econnrefused")) =
    open(None, "http://closed.dual-stack.test:1/", event_ms)
  Nil
}

/// Both orientations matter: the TCP winner must not decide the TLS winner.
pub fn https_uses_the_family_that_completes_verified_tls_test() -> Nil {
  list.each([V4, V6], fn(stalled) {
    use servers <- with_tls_servers([V4, V6], Some(stalled))
    use <- with_hosts([
      #(V4, "tls.dual-stack.test"),
      #(V6, "tls.dual-stack.test"),
    ])
    assert fetch_url(
        Some(servers.roots),
        tls_url("tls.dual-stack.test", servers.port),
        tls_setup_ms,
      )
      == Ok(Nil)
    await_servers(servers)
  })
}

pub fn https_establishment_uses_one_budget_and_closes_timed_out_sockets_test() -> Nil {
  use servers <- with_tls_servers([V4], Some(V4))
  use <- with_hosts([#(V4, "tls.dual-stack.test")])
  let started = albedo_clock.monotonic_ms()
  let assert Error(albedo_http.TimedOut) =
    open(Some(servers.roots), tls_url("tls.dual-stack.test", servers.port), 250)
  let elapsed = albedo_clock.monotonic_ms() - started
  // Allows scheduling overhead, but not the old extra 1000 ms wait.
  assert elapsed < 750
  await_servers(servers)
}

pub fn caller_death_closes_an_in_progress_tls_attempt_test() -> Nil {
  use servers <- with_tls_servers([V4], Some(V4))
  use <- with_hosts([#(V4, "tls.dual-stack.test")])
  let url = tls_url("tls.dual-stack.test", servers.port)
  let caller =
    process.spawn_unlinked(fn() {
      let _ = open(Some(servers.roots), url, 10_000)
      Nil
    })
  let monitor = process.monitor(caller)
  let assert Ok(_) = process.receive(servers.accepted, event_ms)
    as "no TLS connection arrived"
  process.kill(caller)
  assert down(monitor) == Ok(process.Killed) as "the caller is still alive"
  await_servers(servers)
}

pub fn https_checks_dns_and_ip_certificate_identity_test() -> Nil {
  list.each(
    [
      #(V4, "tls.dual-stack.test", True),
      #(V4, "127.0.0.1", True),
      #(V6, "[::1]", True),
      #(V4, "wrong.dual-stack.test", False),
    ],
    fn(case_) {
      let #(family, host, trusted) = case_
      use servers <- with_tls_servers([family], None)
      use <- with_hosts([#(family, host)])
      let result =
        fetch_url(
          Some(servers.roots),
          tls_url(host, servers.port),
          tls_setup_ms,
        )
      case trusted, result {
        True, Ok(Nil) -> Nil
        False, Error(albedo_http.TransportError(_)) -> Nil
        _, _ -> panic as { host <> " answered " <> string.inspect(result) }
      }
      await_servers(servers)
    },
  )
}

/// The buffered client's direct route goes through httpc, which reaches a
/// name over IPv4 only unless its address family is set to try IPv6 first.
pub fn buffered_direct_requests_reach_either_family_test() -> Nil {
  list.each(
    [#(V6, "httpc-v6.dual-stack.test"), #(V4, "httpc-v4.dual-stack.test")],
    fn(case_) {
      let #(family, name) = case_
      use port <- with_listener(family)
      use <- with_hosts([#(family, name)])
      let assert Ok(buffered.Response(200, _, <<"ok">>)) =
        buffered_get(
          None,
          "http://" <> name <> ":" <> int.to_string(port) <> "/",
        )
      Nil
    },
  )
}

/// httpc verifies the server against the options' roots and the URL's name.
pub fn buffered_direct_https_checks_the_certificate_identity_test() -> Nil {
  list.each(
    [#("tls.dual-stack.test", True), #("wrong.dual-stack.test", False)],
    fn(case_) {
      let #(host, trusted) = case_
      use servers <- with_tls_servers([V4], None)
      use <- with_hosts([#(V4, host)])
      let result =
        buffered_get(Some(servers.roots), tls_url(host, servers.port))
      case trusted, result {
        True, Ok(buffered.Response(200, _, <<"ok">>)) -> Nil
        False, Error(buffered.Httpc(_)) -> Nil
        _, _ -> panic as { host <> " answered " <> string.inspect(result) }
      }
      await_servers(servers)
    },
  )
}

/// The client's options, trusting `roots` when given.
fn options(roots: Option(List(Dynamic))) -> albedo_http.Options {
  case roots {
    None -> albedo_http.options()
    Some(roots) ->
      albedo_http.Options(
        ..albedo_http.options(),
        trust: tls.Roots(fn() { roots }),
      )
  }
}

fn open(
  roots: Option(List(Dynamic)),
  url: String,
  timeout_ms: Int,
) -> Result(albedo_http.Connection, albedo_http.Error) {
  albedo_http.open_method(
    options(roots),
    "GET",
    url,
    [],
    string_tree.new(),
    timeout_ms,
  )
}

/// Without TLS servers running, no roots: a direct request still reads the
/// options' trust, which OTP's store would answer only where the machine
/// has one.
fn buffered_get(
  roots: Option(List(Dynamic)),
  url: String,
) -> Result(buffered.Response, buffered.Error) {
  let options = case roots {
    None ->
      albedo_http.Options(
        ..albedo_http.options(),
        trust: tls.Roots(fn() { [] }),
      )
    Some(_) -> options(roots)
  }
  buffered.send(
    options,
    "GET",
    url,
    [],
    None,
    buffered.Timeouts(event_ms, event_ms),
    True,
  )
}

fn fetch(host: String, port: Int) -> Result(Nil, albedo_http.Error) {
  fetch_url(
    None,
    "http://" <> host <> ":" <> int.to_string(port) <> "/",
    event_ms,
  )
}

fn fetch_url(
  roots: Option(List(Dynamic)),
  url: String,
  timeout_ms: Int,
) -> Result(Nil, albedo_http.Error) {
  use connection <- result.map(open(roots, url, timeout_ms))
  use <- albedo_protect.finally(after: fn() { albedo_http.close(connection) })
  let assert Ok(albedo_http.Headers(200, _, False)) =
    albedo_http.receive(connection)
  let assert Ok(albedo_http.Data(<<"ok">>, True)) =
    albedo_http.receive(connection)
  Nil
}

fn tls_url(host: String, port: Int) -> String {
  "https://" <> host <> ":" <> int.to_string(port) <> "/"
}

fn address(family: Family) -> Dynamic {
  case family {
    V4 -> loopback.v4()
    V6 -> loopback.v6()
  }
}

/// A one-shot HTTP answer on the loopback address of one family. A machine
/// with no loopback in that family has nothing to test.
fn with_listener(family: Family, run: fn(Int) -> Nil) -> Nil {
  let listened =
    loopback.listen(0, [
      loopback.Binary,
      loopback.Ip(address(family)),
      loopback.Active(False),
      loopback.Reuseaddr(True),
      case family {
        V4 -> loopback.Inet
        V6 -> loopback.Inet6
      },
    ])
  case listened {
    Error(_) -> Nil
    Ok(listener) -> {
      let server = process.spawn_unlinked(fn() { serve(listener) })
      albedo_protect.finally(
        run: fn() { run(loopback.port(listener)) },
        after: fn() {
          process.kill(server)
          let _ = loopback.close(listener)
          Nil
        },
      )
    }
  }
}

/// An answering listener on IPv4 and, on the same port, one on IPv6 that
/// reports each connection it accepts. Without a loopback in both families,
/// or with the port taken in the second, there is nothing to test.
fn with_both_listeners(run: fn(Int, Subject(Nil)) -> Nil) -> Nil {
  use port <- with_listener(V4)
  let listened =
    loopback.listen(port, [
      loopback.Binary,
      loopback.Ip(loopback.v6()),
      loopback.Active(False),
      loopback.Reuseaddr(True),
      loopback.Inet6,
    ])
  case listened {
    Error(_) -> Nil
    Ok(listener) -> {
      let accepted = process.new_subject()
      let server =
        process.spawn_unlinked(fn() { serve_reporting(listener, accepted) })
      albedo_protect.finally(run: fn() { run(port, accepted) }, after: fn() {
        process.kill(server)
        let _ = loopback.close(listener)
        Nil
      })
    }
  }
}

/// Reports each accepted connection, and answers one that sends a request.
fn serve_reporting(listener: Socket, accepted: Subject(Nil)) -> Nil {
  case loopback.accept(listener) {
    Ok(socket) -> {
      process.send(accepted, Nil)
      case loopback.recv(socket, 0, event_ms) {
        Ok(first) -> {
          let _ =
            recv_request(
              fn(timeout) { loopback.recv(socket, 0, timeout) },
              first,
            )
          let _ = loopback.send(socket, response)
          Nil
        }
        Error(_) -> Nil
      }
      let _ = loopback.close(socket)
      serve_reporting(listener, accepted)
    }
    Error(_) -> Nil
  }
}

fn serve(listener: Socket) -> Nil {
  case loopback.accept(listener) {
    Ok(socket) -> {
      let _ =
        recv_request(fn(timeout) { loopback.recv(socket, 0, timeout) }, <<>>)
      let assert Ok(Nil) = loopback.send(socket, response)
      let _ = loopback.close(socket)
      serve(listener)
    }
    Error(_) -> Nil
  }
}

const response = <<
  "HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\nok",
>>

/// The whole request head: a client may write it in more than one record,
/// and replying and closing before it has all arrived fails its write.
fn recv_request(
  recv: fn(Int) -> Result(BitArray, Dynamic),
  received: BitArray,
) -> BitArray {
  case has_head(received, 0) {
    True -> received
    False -> {
      let assert Ok(more) = recv(event_ms)
      recv_request(recv, <<received:bits, more:bits>>)
    }
  }
}

fn has_head(bytes: BitArray, from: Int) -> Bool {
  case bit_array.slice(bytes, from, 4) {
    Ok(<<"\r\n\r\n">>) -> True
    Ok(_) -> has_head(bytes, from + 1)
    Error(Nil) -> False
  }
}

/// Names resolve to their family's loopback address for the test's duration.
fn with_hosts(hosts: List(#(Family, String)), run: fn() -> Nil) -> Nil {
  with_host_addresses(
    list.map(hosts, fn(host) { #(address(host.0), host.1) }),
    run,
  )
}

/// Names resolve from the in-memory host table for the test's duration.
fn with_host_addresses(
  hosts: List(#(Dynamic, String)),
  run: fn() -> Nil,
) -> Nil {
  let previous = res_option(atom.create("lookup"))
  let assert Ok(lookup) = decode.run(previous, decode.list(decode.dynamic))
  let previous_hosts =
    list.filter_map(get_rc(), fn(option) {
      decode.run(option, {
        use tag <- decode.field(0, atom.decoder())
        use address <- decode.field(1, decode.dynamic)
        use names <- decode.field(2, decode.dynamic)
        case atom.to_string(tag) {
          "host" -> decode.success(#(address, names))
          _ -> decode.failure(#(address, names), "host")
        }
      })
      |> result.replace_error(Nil)
    })
  let _ = set_lookup([atom.to_dynamic(atom.create("file")), ..lookup])
  list.each(hosts, fn(host) {
    let assert Ok(Nil) =
      loopback.ok_or_error(add_host(
        host.0,
        loopback.dynamic_of([charlist.from_string(host.1)]),
      ))
  })
  albedo_protect.finally(run: run, after: fn() {
    list.each(hosts, fn(host) { del_host(host.0) })
    list.each(previous_hosts, fn(host) { add_host(host.0, host.1) })
    set_lookup(lookup)
  })
}

/// Running TLS servers: the port they share, the roots that trust them,
/// each server's pid and monitor, and where each reports a TCP accept.
type Servers {
  Servers(
    port: Int,
    roots: List(Dynamic),
    servers: List(#(Pid, Monitor)),
    accepted: Subject(Pid),
  )
}

/// Raw listeners let one family accept TCP without completing its TLS
/// handshake. The other uses a real certificate signed by a temporary root,
/// which the servers' roots trust.
fn with_tls_servers(
  families: List(Family),
  stalled: Option(Family),
  run: fn(Servers) -> Nil,
) -> Nil {
  let assert Ok(_) = ensure_all_started(atom.create("ssl"))
  let #(server_config, roots) = certificates()
  let #(listeners, port) = tls_listeners(families, 0, [])
  let gate_ready = process.new_subject()
  let gate =
    process.spawn_unlinked(fn() {
      let arrivals = process.new_subject()
      process.send(gate_ready, arrivals)
      release_accepted(arrivals, list.length(listeners), [])
    })
  let assert Ok(arrivals) = process.receive(gate_ready, event_ms)
  let accepted = process.new_subject()
  let servers =
    list.map(listeners, fn(listener) {
      let #(family, socket) = listener
      let pid =
        process.spawn_unlinked(fn() {
          tls_serve(
            socket,
            stalled == Some(family),
            server_config,
            accepted,
            arrivals,
          )
        })
      #(pid, process.monitor(pid))
    })
  albedo_protect.finally(
    run: fn() { run(Servers(port, roots, servers, accepted)) },
    after: fn() {
      process.kill(gate)
      list.each(servers, fn(server) {
        process.kill(server.0)
        process.demonitor_process(server.1)
      })
      list.each(listeners, fn(listener) {
        let _ = loopback.close(listener.1)
        Nil
      })
      drain(accepted)
    },
  )
}

fn drain(accepted: Subject(Pid)) -> Nil {
  case process.receive(accepted, 0) {
    Ok(_) -> drain(accepted)
    Error(Nil) -> Nil
  }
}

fn tls_listeners(
  families: List(Family),
  port: Int,
  listeners: List(#(Family, Socket)),
) -> #(List(#(Family, Socket)), Int) {
  case families {
    [] -> #(list.reverse(listeners), port)
    [family, ..rest] -> {
      let family_options = case family {
        V6 -> [loopback.Inet6, loopback.Ipv6V6only(True)]
        V4 -> [loopback.Inet]
      }
      let assert Ok(socket) =
        loopback.listen(port, [
          loopback.Binary,
          loopback.Ip(address(family)),
          loopback.Active(False),
          loopback.Reuseaddr(True),
          ..family_options
        ])
      tls_listeners(rest, loopback.port(socket), [
        #(family, socket),
        ..listeners
      ])
    }
  }
}

/// Neither handshake advances until every TCP attempt reaches its listener.
fn release_accepted(
  arrivals: Subject(Subject(Nil)),
  left: Int,
  accepted: List(Subject(Nil)),
) -> Nil {
  case left {
    0 -> list.each(accepted, process.send(_, Nil))
    _ -> {
      let proceed = process.receive_forever(arrivals)
      release_accepted(arrivals, left - 1, [proceed, ..accepted])
    }
  }
}

fn tls_serve(
  listener: Socket,
  stalled: Bool,
  config: Dynamic,
  accepted: Subject(Pid),
  arrivals: Subject(Subject(Nil)),
) -> Nil {
  let assert Ok(socket) = loopback.accept_within(listener, tls_setup_ms)
  process.send(accepted, process.self())
  let proceed = process.new_subject()
  process.send(arrivals, proceed)
  let assert Ok(Nil) = process.receive(proceed, tls_setup_ms)
    as "the other family did not connect"
  case stalled {
    True -> await_peer_close(socket)
    False ->
      case ssl_handshake(socket, config, tls_setup_ms) {
        Ok(secure) -> {
          let request =
            recv_request(fn(timeout) { ssl_recv(secure, 0, timeout) }, <<>>)
          let assert Ok(request) = bit_array.to_string(request)
          assert string.contains(request, "GET ")
          let assert Ok(Nil) = loopback.ok_or_error(ssl_send(secure, response))
          let _ = ssl_close(secure)
          Nil
        }
        Error(_) -> {
          let _ = loopback.close(socket)
          Nil
        }
      }
  }
}

fn await_peer_close(socket: Socket) -> Nil {
  case loopback.recv(socket, 0, tls_setup_ms) {
    Ok(_handshake) -> await_peer_close(socket)
    Error(reason) -> {
      assert reason == loopback.closed() as "the peer did not close"
    }
  }
}

/// Waits for each server to finish normally.
fn await_servers(servers: Servers) -> Nil {
  list.each(servers.servers, fn(server) {
    case down(server.1) {
      Ok(process.Normal) -> Nil
      Ok(reason) ->
        panic as { "a TLS server failed: " <> string.inspect(reason) }
      Error(Nil) -> panic as "a TLS server is still running"
    }
  })
}

fn down(monitor: Monitor) -> Result(process.ExitReason, Nil) {
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(down) { down.reason })
  |> process.selector_receive(event_ms)
}

/// A temporary root, a server certificate for `tls.dual-stack.test`,
/// 127.0.0.1 and ::1 signed by it, as `#(server ssl options, client roots)`.
fn certificates() -> #(Dynamic, List(Dynamic)) {
  let a = atom.create
  // `{namedCurve, secp256r1}` and `{digest, sha256}`.
  let key = [
    loopback.dynamic_of(#(
      a("key"),
      #(a("namedCurve"), #(1, 2, 840, 10_045, 3, 1, 7)),
    )),
    loopback.dynamic_of(#(a("digest"), a("sha256"))),
  ]
  // A subjectAltName extension, as public_key's 'Extension' record.
  let names =
    loopback.dynamic_of(
      #(a("Extension"), #(2, 5, 29, 17), False, [
        loopback.dynamic_of(#(
          a("dNSName"),
          charlist.from_string("tls.dual-stack.test"),
        )),
        loopback.dynamic_of(#(a("iPAddress"), <<127, 0, 0, 1>>)),
        loopback.dynamic_of(#(a("iPAddress"), <<0:size(120), 1>>)),
      ]),
    )
  let chain = fn(peer) {
    dict.from_list([
      #(a("root"), loopback.dynamic_of(key)),
      #(a("intermediates"), loopback.dynamic_of([])),
      #(a("peer"), loopback.dynamic_of(peer)),
    ])
  }
  let data =
    pkix_test_data(
      dict.from_list([
        #(
          a("server_chain"),
          chain([loopback.dynamic_of(#(a("extensions"), [names])), ..key]),
        ),
        #(a("client_chain"), chain(key)),
      ]),
    )
  let assert Ok(#(server, client)) =
    decode.run(data, {
      use server <- decode.field(a("server_config"), decode.dynamic)
      use client <- decode.field(a("client_config"), decode.dynamic)
      decode.success(#(server, client))
    })
  let assert Ok(roots) =
    decode.run(
      proplists_get_value(a("cacerts"), client),
      decode.list(decode.dynamic),
    )
  #(server, roots)
}

@external(erlang, "public_key", "pkix_test_data")
fn pkix_test_data(
  chains: dict.Dict(atom.Atom, dict.Dict(atom.Atom, Dynamic)),
) -> Dynamic

@external(erlang, "proplists", "get_value")
fn proplists_get_value(key: atom.Atom, list: Dynamic) -> Dynamic

@external(erlang, "application", "ensure_all_started")
fn ensure_all_started(application: atom.Atom) -> Result(Dynamic, Dynamic)

type SslSocket

@external(erlang, "ssl", "handshake")
fn ssl_handshake(
  socket: Socket,
  options: Dynamic,
  timeout_ms: Int,
) -> Result(SslSocket, Dynamic)

@external(erlang, "ssl", "recv")
fn ssl_recv(
  socket: SslSocket,
  length: Int,
  timeout_ms: Int,
) -> Result(BitArray, Dynamic)

@external(erlang, "ssl", "send")
fn ssl_send(socket: SslSocket, bytes: BitArray) -> Dynamic

@external(erlang, "ssl", "close")
fn ssl_close(socket: SslSocket) -> Dynamic

@external(erlang, "inet_db", "res_option")
fn res_option(option: atom.Atom) -> Dynamic

@external(erlang, "inet_db", "get_rc")
fn get_rc() -> List(Dynamic)

@external(erlang, "inet_db", "set_lookup")
fn set_lookup(lookup: List(Dynamic)) -> Dynamic

@external(erlang, "inet_db", "add_host")
fn add_host(address: Dynamic, names: Dynamic) -> Dynamic

@external(erlang, "inet_db", "del_host")
fn del_host(address: Dynamic) -> Dynamic
