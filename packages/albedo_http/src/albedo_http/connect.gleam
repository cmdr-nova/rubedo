//// Select a usable connection under one establishment deadline. HTTP bytes
//// are sent only by the transport after this function returns.
////
//// A coordinator process starts one attempt process per address family, the
//// second only once the first has been slow or has failed, and adopts the
//// first socket that finishes connecting, and for HTTPS certificate
//// verification. Only the coordinator receives attempt
//// messages, so an attempt that finishes late cannot reach the caller. A
//// guardian process ends the coordinator when the caller dies, including
//// while it is inside a socket ownership operation. The socket and TLS calls
//// themselves are direct bindings to gen_tcp, ssl, inet and public_key.

import albedo_clock
import albedo_http/address as ip_address
import albedo_http/proxy
import albedo_http/route.{type Route, Direct, Proxy}
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/result

pub type Transport {
  Tcp
  Tls
}

pub type Family {
  Ipv4
  Ipv6
}

/// Where a connection goes. TLS verifies `host`. `pinned` holds the
/// addresses a checked request found for it and may dial; a direct
/// connection then dials only those, and socks5 hands the proxy the first.
/// When it is empty the resolver or the proxy reads `host`.
pub type Endpoint {
  Endpoint(
    transport: Transport,
    host: String,
    port: Int,
    pinned: List(ip_address.Address),
  )
}

pub type Socket

pub type SocketOptions

pub type Reason

pub type Error {
  DeadlineExpired
  ConnectionFailed(reason: Reason)
}

// The atoms name the phase the native dial reports a failure in.
type Phase {
  Connecting
  VerifyingTls
  Transferring
}

type Failure {
  Failure(family: Family, phase: Phase, reason: Reason)
}

type Attempt {
  Attempt(
    pid: Pid,
    monitor: Monitor,
    family: Family,
    transfers: Subject(Result(Nil, Reason)),
  )
}

// What attempts tell the coordinator.
type Report {
  Ready(pid: Pid, socket: Socket, adopt: Subject(Nil))
  Failed(pid: Pid, phase: Phase, reason: Reason)
}

type Event {
  Reported(Report)
  AttemptDown(pid: Pid, monitor: Monitor, reason: Dynamic)
  Ignored
  WaitExpired
}

// The attempts that have not stopped yet, every attempt started, the ones
// that already reported a failure, and the sockets the coordinator owns.
type Coordinator {
  Coordinator(
    caller: Pid,
    publishing: Subject(Socket),
    reports: Subject(Report),
    attempts: List(Attempt),
    started: List(Attempt),
    reported: List(Pid),
    sockets: List(Socket),
  )
}

// The families not dialed yet, when the next one is due, and how to dial it.
type Later {
  Later(
    families: List(Family),
    due_ms: Int,
    begin: fn(Coordinator, Family) -> Attempt,
  )
}

/// How long one family has to itself before the next is dialed beside it:
/// the connection attempt delay RFC 8305 recommends. Dialing every family at
/// once left a server that answers on both with a second connection beside
/// most requests, closed before a byte was sent.
const stagger_ms = 250

type Outcome {
  Finished(result: Result(Socket, Error), acknowledge: Subject(Nil))
  Publishing(socket: Socket)
  CoordinatorDown(reason: Dynamic)
}

// `{connector_exit, Reason}` and `{attempt_exit, Reason}`, as connection
// failure reasons.
type Exit {
  ConnectorExit(reason: Dynamic)
  AttemptExit(reason: Dynamic)
}

// Reasons this module tests for.
type Known {
  Timeout
  Nxdomain
  Eafnosupport
  Enetunreach
  Eaddrnotavail
  Einval
}

type SpawnOption {
  Link
  Monitor
}

/// A fresh connection's budget covers DNS, TCP, proxy negotiation, TLS, and
/// socket handoff. Cleanup confirms worker termination even when the deadline
/// has already expired.
pub fn connect(
  endpoint: Endpoint,
  options: SocketOptions,
  tls_options: SocketOptions,
  timeout_ms: Int,
  route: Route,
) -> Result(Socket, Error) {
  let deadline_ms = albedo_clock.monotonic_ms() + timeout_ms
  let families = case route, endpoint.pinned {
    Direct, [] -> families(endpoint.host)
    Direct, pinned ->
      list.filter([Ipv4, Ipv6], fn(family) {
        result.is_ok(pinned_for(pinned, family))
      })
    Proxy(host:, ..), _ -> families(host)
  }
  with_coordinator(fn(coordinator) {
    let later =
      Later(families, 0, fn(coordinator, family) {
        start(
          coordinator,
          endpoint,
          family,
          options,
          tls_options,
          deadline_ms,
          route,
        )
      })
    let #(result, coordinator) = choose(coordinator, [], later, [], deadline_ms)
    let coordinator = cleanup(coordinator)
    case result {
      Ok(socket) ->
        case publish(coordinator, socket, deadline_ms) {
          #(Ok(socket), coordinator) -> #(Ok(socket), coordinator)
          #(Error(reason), coordinator) -> #(
            Error(connection_error(reason)),
            coordinator,
          )
        }
      Error(error) -> #(Error(error), coordinator)
    }
  })
}

// `pending` holds the attempts that have not failed yet. The coordinator's
// own list keeps every attempt until its monitor reports that it stopped.
// The next family in `later` is dialed when no attempt is pending, so a
// failure never waits out the stagger, and when the stagger has passed.
fn choose(
  coordinator: Coordinator,
  pending: List(Attempt),
  later: Later,
  failures: List(Failure),
  deadline_ms: Int,
) -> #(Result(Socket, Error), Coordinator) {
  let now = albedo_clock.monotonic_ms()
  case remaining(deadline_ms), pending, later.families {
    0, _, _ -> #(Error(DeadlineExpired), coordinator)
    _, [], [] -> #(Error(choose_error(list.reverse(failures))), coordinator)
    _, _, [family, ..rest] if pending == [] || later.due_ms <= now -> {
      let attempt = later.begin(coordinator, family)
      let coordinator =
        Coordinator(
          ..coordinator,
          attempts: [attempt, ..coordinator.attempts],
          started: [attempt, ..coordinator.started],
        )
      choose(
        coordinator,
        list.append(pending, [attempt]),
        Later(..later, families: rest, due_ms: now + stagger_ms),
        failures,
        deadline_ms,
      )
    }
    _, _, _ -> {
      let #(event, coordinator) =
        receive_event(coordinator, wait_until(later, deadline_ms))
      handle_event(event, coordinator, pending, later, failures, deadline_ms)
    }
  }
}

fn handle_event(
  event: Event,
  coordinator: Coordinator,
  pending: List(Attempt),
  later: Later,
  failures: List(Failure),
  deadline_ms: Int,
) -> #(Result(Socket, Error), Coordinator) {
  case event {
    Reported(Ready(pid, socket, adopt_subject)) ->
      handle_ready(
        coordinator,
        pending,
        later,
        failures,
        pid,
        socket,
        adopt_subject,
        deadline_ms,
      )
    Reported(Failed(pid, phase, reason)) ->
      case find(coordinator.attempts, pid) {
        Ok(attempt) ->
          failed(
            coordinator,
            pending,
            later,
            failures,
            attempt,
            phase,
            reason,
            deadline_ms,
          )
        Error(Nil) -> choose(coordinator, pending, later, failures, deadline_ms)
      }
    AttemptDown(pid, monitor, reason) ->
      handle_attempt_down(
        coordinator,
        pending,
        later,
        failures,
        pid,
        monitor,
        reason,
        deadline_ms,
      )
    // The deadline, or the stagger: the next pass tells which.
    Ignored | WaitExpired ->
      choose(coordinator, pending, later, failures, deadline_ms)
  }
}

fn handle_ready(
  coordinator: Coordinator,
  pending: List(Attempt),
  later: Later,
  failures: List(Failure),
  pid: Pid,
  socket: Socket,
  adopt_subject: Subject(Nil),
  deadline_ms: Int,
) -> #(Result(Socket, Error), Coordinator) {
  case find(coordinator.attempts, pid) {
    Error(Nil) -> choose(coordinator, pending, later, failures, deadline_ms)
    Ok(attempt) ->
      case adopt(coordinator, attempt, adopt_subject, socket, deadline_ms) {
        #(Ok(socket), coordinator) -> #(Ok(socket), coordinator)
        #(Error(reason), coordinator) ->
          failed(
            coordinator,
            pending,
            later,
            failures,
            attempt,
            Transferring,
            reason,
            deadline_ms,
          )
      }
  }
}

fn handle_attempt_down(
  coordinator: Coordinator,
  pending: List(Attempt),
  later: Later,
  failures: List(Failure),
  pid: Pid,
  monitor: Monitor,
  reason: Dynamic,
  deadline_ms: Int,
) -> #(Result(Socket, Error), Coordinator) {
  let attempt =
    list.find(coordinator.attempts, fn(attempt) {
      attempt.pid == pid && attempt.monitor == monitor
    })
  let coordinator = forget(coordinator, pid)
  case attempt, list.contains(coordinator.reported, pid) {
    Ok(attempt), False ->
      failed(
        coordinator,
        pending,
        later,
        failures,
        attempt,
        Connecting,
        coerce(AttemptExit(reason)),
        deadline_ms,
      )
    _, _ -> choose(coordinator, pending, later, failures, deadline_ms)
  }
}

// When to stop waiting for an event: at the deadline, or sooner when another
// family is still to be dialed.
fn wait_until(later: Later, deadline_ms: Int) -> Int {
  case later.families {
    [] -> deadline_ms
    _ -> int.min(deadline_ms, later.due_ms)
  }
}

fn failed(
  coordinator: Coordinator,
  pending: List(Attempt),
  later: Later,
  failures: List(Failure),
  attempt: Attempt,
  phase: Phase,
  reason: Reason,
  deadline_ms: Int,
) -> #(Result(Socket, Error), Coordinator) {
  let failures = case list.contains(pending, attempt) {
    True -> [Failure(attempt.family, phase, reason), ..failures]
    False -> failures
  }
  choose(
    coordinator,
    list.filter(pending, fn(entry) { entry != attempt }),
    later,
    failures,
    deadline_ms,
  )
}

// A refusal on one family must not hide certificate verification failure on
// the other. Otherwise prefer a substantive failure over an absent family.
fn choose_error(failures: List(Failure)) -> Error {
  case
    list.find(failures, fn(failure) {
      case failure.phase {
        VerifyingTls -> True
        Connecting | Transferring -> False
      }
    })
  {
    Ok(failure) -> connection_error(failure.reason)
    Error(_) -> choose_connection_error(failures)
  }
}

fn choose_connection_error(failures: List(Failure)) -> Error {
  case list.find(failures, fn(failure) { !is_missing_family(failure.reason) }) {
    Ok(failure) -> connection_error(failure.reason)
    Error(_) ->
      case list.find(failures, fn(failure) { failure.family == Ipv4 }) {
        Ok(failure) -> connection_error(failure.reason)
        Error(_) ->
          case failures {
            [failure, ..] -> connection_error(failure.reason)
            [] -> DeadlineExpired
          }
      }
  }
}

fn connection_error(reason: Reason) -> Error {
  use <- bool.guard(when: reason == coerce(Timeout), return: DeadlineExpired)
  ConnectionFailed(reason)
}

fn is_missing_family(reason: Reason) -> Bool {
  list.contains(
    [Nxdomain, Eafnosupport, Enetunreach, Eaddrnotavail, Einval],
    coerce(reason),
  )
}

// An IP literal uses only its own family; a hostname tries both.
fn families(host: String) -> List(Family) {
  case parse_address(charlist.from_string(host)) {
    Ok(address) ->
      case tuple_size(address) {
        4 -> [Ipv4]
        _ -> [Ipv6]
      }
    Error(_) -> [Ipv4, Ipv6]
  }
}

// The first pinned address of `family`, as gen_tcp dials it.
fn pinned_for(
  pinned: List(ip_address.Address),
  family: Family,
) -> Result(Dynamic, Nil) {
  let size = case family {
    Ipv4 -> 4
    Ipv6 -> 8
  }
  list.map(pinned, ip_address.to_tuple)
  |> list.find(fn(tuple) { tuple_size(tuple) == size })
}

// Runs `run` in a coordinator process and returns its result in the caller.
// The coordinator announces a socket before handing it over, so the caller
// can close it even when the coordinator dies before reporting its result.
fn with_coordinator(
  run: fn(Coordinator) -> #(Result(Socket, Error), Coordinator),
) -> Result(Socket, Error) {
  let caller = process.self()
  let outcomes = process.new_subject()
  let publishing = process.new_subject()
  let #(pid, monitor) =
    spawn_monitor(fn() { coordinate(caller, outcomes, publishing, run) })
  process.spawn_unlinked(fn() { guard(caller, pid) })
  let selector =
    process.new_selector()
    |> process.select(outcomes)
    |> process.select_map(publishing, Publishing)
    |> process.select_specific_monitor(monitor, fn(down) {
      CoordinatorDown(exit_reason(down))
    })
  await_result(selector, monitor, Error(Nil))
}

fn coordinate(
  caller: Pid,
  outcomes: Subject(Outcome),
  publishing: Subject(Socket),
  run: fn(Coordinator) -> #(Result(Socket, Error), Coordinator),
) -> Nil {
  process.trap_exits(True)
  let coordinator =
    Coordinator(
      caller:,
      publishing:,
      reports: process.new_subject(),
      attempts: [],
      started: [],
      reported: [],
      sockets: [],
    )
  // Every attempt is linked to the coordinator, so if `run` crashes the
  // attempts end with it and retained sockets close with their owner.
  let #(result, coordinator) = run(coordinator)
  close_retained(cleanup(coordinator))
  let acknowledge = process.new_subject()
  process.send(outcomes, Finished(result, acknowledge))
  process.receive_forever(acknowledge)
}

fn await_result(
  selector: process.Selector(Outcome),
  monitor: Monitor,
  published: Result(Socket, Nil),
) -> Result(Socket, Error) {
  case process.selector_receive_forever(selector) {
    Publishing(socket) -> await_result(selector, monitor, Ok(socket))
    Finished(result, acknowledge) -> {
      process.send(acknowledge, Nil)
      let _down =
        process.new_selector()
        |> process.select_specific_monitor(monitor, fn(_) { Nil })
        |> process.selector_receive_forever
      case result, published {
        Error(_), Ok(socket) -> close_socket(socket)
        _, _ -> Nil
      }
      result
    }
    CoordinatorDown(reason) -> {
      case published {
        Ok(socket) -> close_socket(socket)
        Error(Nil) -> Nil
      }
      Error(ConnectionFailed(coerce(ConnectorExit(reason))))
    }
  }
}

fn guard(caller: Pid, coordinator: Pid) -> Nil {
  let caller_monitor = process.monitor(caller)
  let coordinator_monitor = process.monitor(coordinator)
  let caller_died =
    process.new_selector()
    |> process.select_specific_monitor(caller_monitor, fn(_) { True })
    |> process.select_specific_monitor(coordinator_monitor, fn(_) { False })
    |> process.selector_receive_forever
  case caller_died {
    True -> process.kill(coordinator)
    False -> Nil
  }
}

fn start(
  coordinator: Coordinator,
  endpoint: Endpoint,
  family: Family,
  options: SocketOptions,
  tls_options: SocketOptions,
  deadline_ms: Int,
  route: Route,
) -> Attempt {
  let owner = process.self()
  let reports = coordinator.reports
  let transfers = process.new_subject()
  let #(pid, monitor) =
    spawn_opt(
      fn() {
        let self = process.self()
        case
          tunnel(endpoint, family, options, tls_options, deadline_ms, route)
        {
          Ok(socket) -> {
            let adopt = process.new_subject()
            process.send(reports, Ready(self, socket, adopt))
            process.receive_forever(adopt)
            let transfer = controlling_process(socket, owner)
            process.send(transfers, transfer)
            case transfer {
              Ok(Nil) -> Nil
              Error(_) -> close_socket(socket)
            }
          }
          Error(#(phase, reason)) ->
            process.send(reports, Failed(self, phase, reason))
        }
      },
      [Link, Monitor],
    )
  Attempt(pid:, monitor:, family:, transfers:)
}

fn receive_event(
  coordinator: Coordinator,
  deadline_ms: Int,
) -> #(Event, Coordinator) {
  let event =
    process.new_selector()
    |> process.select_map(coordinator.reports, Reported)
    |> process.select_monitors(fn(down) {
      case down {
        process.ProcessDown(monitor, pid, _) ->
          AttemptDown(pid, monitor, exit_reason(down))
        process.PortDown(..) -> Ignored
      }
    })
    |> process.select_trapped_exits(fn(_) { Ignored })
    |> process.selector_receive(remaining(deadline_ms))
  case event {
    Ok(Reported(Failed(pid, ..)) as event) -> #(
      event,
      Coordinator(..coordinator, reported: [pid, ..coordinator.reported]),
    )
    Ok(event) -> #(event, coordinator)
    Error(Nil) -> #(WaitExpired, coordinator)
  }
}

fn adopt(
  coordinator: Coordinator,
  attempt: Attempt,
  adopt_subject: Subject(Nil),
  socket: Socket,
  deadline_ms: Int,
) -> #(Result(Socket, Reason), Coordinator) {
  process.send(adopt_subject, Nil)
  let transferred =
    process.new_selector()
    |> process.select_map(attempt.transfers, Ok)
    |> process.select_specific_monitor(attempt.monitor, fn(down) {
      Error(exit_reason(down))
    })
    |> process.selector_receive(remaining(deadline_ms))
  case transferred {
    Ok(Ok(Ok(Nil))) -> {
      let coordinator =
        Coordinator(..coordinator, sockets: [socket, ..coordinator.sockets])
      case remaining(deadline_ms) {
        0 -> #(Error(coerce(Timeout)), coordinator)
        _ -> #(Ok(socket), coordinator)
      }
    }
    Ok(Ok(Error(reason))) -> #(Error(reason), coordinator)
    Ok(Error(reason)) -> #(
      Error(coerce(AttemptExit(reason))),
      forget(coordinator, attempt.pid),
    )
    Error(Nil) -> #(Error(coerce(Timeout)), coordinator)
  }
}

// Kills every attempt still running and waits for each to stop. A monitor's
// down message is an ordering barrier: every earlier message from that
// attempt has arrived before it, so draining afterwards cannot miss a reply.
fn cleanup(coordinator: Coordinator) -> Coordinator {
  list.each(coordinator.attempts, fn(attempt) { process.kill(attempt.pid) })
  list.each(coordinator.attempts, fn(attempt) {
    process.new_selector()
    |> process.select_specific_monitor(attempt.monitor, fn(_) { Nil })
    |> process.selector_receive_forever
  })
  let drain =
    list.fold(
      coordinator.started,
      process.new_selector()
        |> process.select_map(coordinator.reports, fn(_) { Nil })
        |> process.select_trapped_exits(fn(_) { Nil }),
      fn(selector, attempt) {
        process.select_map(selector, attempt.transfers, fn(_) { Nil })
      },
    )
  drain_all(drain)
  Coordinator(..coordinator, attempts: [])
}

fn drain_all(selector: process.Selector(Nil)) -> Nil {
  case process.selector_receive(selector, 0) {
    Ok(Nil) -> drain_all(selector)
    Error(Nil) -> Nil
  }
}

fn publish(
  coordinator: Coordinator,
  socket: Socket,
  deadline_ms: Int,
) -> #(Result(Socket, Reason), Coordinator) {
  use <- bool.lazy_guard(when: remaining(deadline_ms) == 0, return: fn() {
    #(Error(coerce(Timeout)), coordinator)
  })
  // Announce before transfer so the caller can close the socket even if
  // the coordinator dies before publishing its terminal result.
  process.send(coordinator.publishing, socket)
  case controlling_process(socket, coordinator.caller) {
    Error(reason) -> #(Error(reason), coordinator)
    Ok(Nil) -> {
      let coordinator =
        Coordinator(
          ..coordinator,
          sockets: list.filter(coordinator.sockets, fn(kept) { kept != socket }),
        )
      case remaining(deadline_ms) {
        0 -> {
          close_socket(socket)
          #(Error(coerce(Timeout)), coordinator)
        }
        _ -> #(Ok(socket), coordinator)
      }
    }
  }
}

fn close_retained(coordinator: Coordinator) -> Nil {
  list.each(coordinator.sockets, close_socket)
}

fn find(attempts: List(Attempt), pid: Pid) -> Result(Attempt, Nil) {
  list.find(attempts, fn(attempt) { attempt.pid == pid })
}

fn forget(coordinator: Coordinator, pid: Pid) -> Coordinator {
  Coordinator(
    ..coordinator,
    attempts: list.filter(coordinator.attempts, fn(attempt) {
      attempt.pid != pid
    }),
  )
}

fn remaining(deadline_ms: Int) -> Int {
  case deadline_ms - albedo_clock.monotonic_ms() {
    left if left > 0 -> left
    _ -> 0
  }
}

// The raw exit reason, as Erlang reports it.
fn exit_reason(down: process.Down) -> Dynamic {
  case down.reason {
    process.Normal -> coerce(process.Normal)
    process.Killed -> coerce(process.Killed)
    process.Abnormal(reason) -> reason
  }
}

// Through a proxy, TCP reaches the proxy and TLS verifies the destination.
fn tunnel(
  endpoint: Endpoint,
  family: Family,
  options: SocketOptions,
  tls_options: SocketOptions,
  deadline_ms: Int,
  route: Route,
) -> Result(Socket, #(Phase, Reason)) {
  case route {
    Direct -> dial(endpoint, family, options, tls_options, deadline_ms)
    Proxy(scheme, host, port) ->
      tunnel_proxy(
        endpoint,
        family,
        options,
        tls_options,
        deadline_ms,
        scheme,
        host,
        port,
      )
  }
}

fn tunnel_proxy(
  endpoint: Endpoint,
  family: Family,
  options: SocketOptions,
  tls_options: SocketOptions,
  deadline_ms: Int,
  scheme: route.Scheme,
  host: String,
  port: Int,
) -> Result(Socket, #(Phase, Reason)) {
  let via = Endpoint(Tcp, host, port, [])
  use socket <- result.try(dial(via, family, options, tls_options, deadline_ms))
  let #(_, tcp): #(Transport, proxy.Socket) = coerce(socket)
  let target = endpoint.host
  let asked = case endpoint.pinned {
    [first, ..] -> ip_address.to_string(first)
    [] -> target
  }
  case
    proxy.negotiate(tcp, scheme, asked, endpoint.port, deadline_ms),
    endpoint.transport
  {
    Error(Nil), _ -> {
      close_socket(socket)
      Error(#(Connecting, coerce(atom.create("proxy_refused"))))
    }
    Ok(Nil), Tcp -> Ok(socket)
    Ok(Nil), Tls ->
      upgrade(tcp, address(target), tls_options, deadline_ms)
      |> result.map_error(fn(reason) { #(VerifyingTls, reason) })
  }
}

/// Where a dial goes: an IP literal, or a name the resolver looks up.
type Address {
  IpAddress(ip: Dynamic)
  HostName(name: Charlist)
}

fn address(host: String) -> Address {
  let name = binary_to_list(host)
  case parse_address(name) {
    Ok(ip) -> IpAddress(ip)
    Error(_) -> HostName(name)
  }
}

fn address_term(address: Address) -> Dynamic {
  case address {
    IpAddress(ip) -> ip
    HostName(name) -> coerce(name)
  }
}

/// The native socket family a dial asks gen_tcp for.
type NativeFamily {
  Inet
  Inet6
}

/// Connects to `endpoint` over `family`, then upgrades to TLS when the
/// endpoint asks for it. The phase names where a failure happened.
fn dial(
  endpoint: Endpoint,
  family: Family,
  options: SocketOptions,
  tls_options: SocketOptions,
  deadline_ms: Int,
) -> Result(Socket, #(Phase, Reason)) {
  let address = address(endpoint.host)
  let native = case family {
    Ipv4 -> Inet
    Ipv6 -> Inet6
  }
  let wait = remaining(deadline_ms)
  use <- bool.lazy_guard(when: wait == 0, return: fn() {
    Error(#(Connecting, timeout()))
  })
  let options = coerce([coerce(native), ..coerce(options)])
  let dialed =
    pinned_for(endpoint.pinned, family)
    |> result.unwrap(address_term(address))
  use tcp <- result.try(
    gen_tcp_connect(dialed, endpoint.port, options, wait)
    |> result.map_error(fn(reason) { #(Connecting, reason) }),
  )
  mark_bulk(tcp, native)
  case endpoint.transport {
    Tcp -> Ok(coerce(#(Tcp, tcp)))
    Tls ->
      upgrade(tcp, address, tls_options, deadline_ms)
      |> result.map_error(fn(reason) { #(VerifyingTls, reason) })
  }
}

/// Marks the connection DSCP CS1 (bulk), so routers that queue by DSCP and
/// Wi-Fi's background access category send games and calls ahead of a
/// multi-megabyte request upload. A platform that refuses the option leaves
/// the connection unmarked.
fn mark_bulk(tcp: proxy.Socket, family: NativeFamily) -> Nil {
  let _marked = case family {
    Inet -> inet_setopts(tcp, [Tos(32)])
    Inet6 -> inet_setopts(tcp, [Tclass(32)])
  }
  Nil
}

type MarkOption {
  Tos(Int)
  Tclass(Int)
}

/// Upgrades `tcp` to TLS within the deadline. An IP literal gets no SNI,
/// and its certificate must name that address.
fn upgrade(
  tcp: proxy.Socket,
  address: Address,
  tls_options: SocketOptions,
  deadline_ms: Int,
) -> Result(Socket, Reason) {
  let options = case address {
    IpAddress(_) ->
      coerce([
        coerce(#(ServerNameIndication, Disable)),
        ..proplists_delete(ServerNameIndication, coerce(tls_options))
      ])
    HostName(_) -> tls_options
  }
  case remaining(deadline_ms) {
    0 -> {
      let _closed = gen_tcp_close(tcp)
      Error(timeout())
    }
    timeout ->
      case ssl_connect(tcp, options, timeout) {
        Ok(tls) -> verify_ip(tls, address)
        Error(reason) -> {
          let _closed = gen_tcp_close(tcp)
          Error(reason)
        }
      }
  }
}

fn verify_ip(tls: Dynamic, address: Address) -> Result(Socket, Reason) {
  case address {
    HostName(_) -> Ok(coerce(#(Tls, tls)))
    IpAddress(ip) ->
      case ssl_peercert(tls) {
        Ok(certificate) ->
          case pkix_verify_hostname(certificate, [#(Ip, ip)]) {
            True -> Ok(coerce(#(Tls, tls)))
            False -> {
              let _closed = ssl_close(tls)
              Error(
                coerce(#(
                  TlsAlert,
                  #(BadCertificate, charlist.from_string("IP address mismatch")),
                )),
              )
            }
          }
        Error(reason) -> {
          let _closed = ssl_close(tls)
          Error(reason)
        }
      }
  }
}

fn timeout() -> Reason {
  coerce(atom.create("timeout"))
}

type TlsTerm {
  ServerNameIndication
  Disable
  Ip
  TlsAlert
  BadCertificate
}

@external(erlang, "gen_tcp", "connect")
fn gen_tcp_connect(
  address: Dynamic,
  port: Int,
  options: SocketOptions,
  timeout: Int,
) -> Result(proxy.Socket, Reason)

@external(erlang, "gen_tcp", "close")
fn gen_tcp_close(socket: proxy.Socket) -> Dynamic

@external(erlang, "inet", "setopts")
fn inet_setopts(socket: proxy.Socket, options: List(MarkOption)) -> Dynamic

@external(erlang, "ssl", "connect")
fn ssl_connect(
  socket: proxy.Socket,
  options: SocketOptions,
  timeout: Int,
) -> Result(Dynamic, Reason)

@external(erlang, "ssl", "peercert")
fn ssl_peercert(socket: Dynamic) -> Result(Dynamic, Reason)

@external(erlang, "ssl", "close")
fn ssl_close(socket: Dynamic) -> Dynamic

@external(erlang, "public_key", "pkix_verify_hostname")
fn pkix_verify_hostname(
  certificate: Dynamic,
  references: List(#(TlsTerm, Dynamic)),
) -> Bool

@external(erlang, "proplists", "delete")
fn proplists_delete(key: TlsTerm, options: List(Dynamic)) -> List(Dynamic)

@external(erlang, "erlang", "binary_to_list")
fn binary_to_list(text: String) -> Charlist

fn controlling_process(socket: Socket, owner: Pid) -> Result(Nil, Reason) {
  let #(transport, raw): #(Transport, Dynamic) = coerce(socket)
  let answer = case transport {
    Tcp -> gen_tcp_controlling_process(raw, owner)
    Tls -> ssl_controlling_process(raw, owner)
  }
  case answer == atom.to_dynamic(atom.create("ok")) {
    True -> Ok(Nil)
    False -> {
      let #(_, reason): #(Dynamic, Reason) = coerce(answer)
      Error(reason)
    }
  }
}

fn close_socket(socket: Socket) -> Nil {
  let #(transport, raw): #(Transport, Dynamic) = coerce(socket)
  let _closed = case transport {
    Tcp -> gen_tcp_close(coerce(raw))
    Tls -> ssl_close(raw)
  }
  Nil
}

@external(erlang, "gen_tcp", "controlling_process")
fn gen_tcp_controlling_process(socket: Dynamic, owner: Pid) -> Dynamic

@external(erlang, "ssl", "controlling_process")
fn ssl_controlling_process(socket: Dynamic, owner: Pid) -> Dynamic

@external(erlang, "inet", "parse_address")
fn parse_address(host: Charlist) -> Result(Dynamic, Dynamic)

@external(erlang, "erlang", "tuple_size")
fn tuple_size(tuple: Dynamic) -> Int

@external(erlang, "erlang", "spawn_monitor")
fn spawn_monitor(run: fn() -> Nil) -> #(Pid, Monitor)

@external(erlang, "erlang", "spawn_opt")
fn spawn_opt(run: fn() -> Nil, options: List(SpawnOption)) -> #(Pid, Monitor)

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b
