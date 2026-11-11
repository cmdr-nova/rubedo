//// MCP client owner lifetime: E2E cannot kill an owner at a chosen point
//// inside client startup, hold one request in flight, or inspect the
//// client's stdio port, so these drive the real client against the fake
//// stdio server and a minimal local HTTP fake.

import albedo/harness/extensions/mcp/client
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process.{type Pid, type Subject}
import gleeunit/should

@external(erlang, "albedo_mcp_client_test_support", "stdio_transport")
fn stdio_transport(
  mode: String,
  delay: String,
) -> #(client.Transport, String, String, String)

@external(erlang, "albedo_mcp_client_test_support", "file_exists")
fn file_exists(path: String) -> Bool

@external(erlang, "albedo_mcp_client_test_support", "wait_file")
fn wait_file(path: String, timeout_ms: Int) -> Bool

@external(erlang, "albedo_mcp_client_test_support", "port_count")
fn port_count(pid: Pid) -> Int

@external(erlang, "albedo_mcp_client_test_support", "start_http_fake")
fn start_http_fake() -> Pid

@external(erlang, "albedo_mcp_client_test_support", "http_transport")
fn http_transport(fake: Pid) -> client.Transport

@external(erlang, "albedo_mcp_client_test_support", "http_hold_calls")
fn http_hold_calls(fake: Pid) -> Nil

@external(erlang, "albedo_mcp_client_test_support", "http_await_held")
fn http_await_held(fake: Pid, timeout_ms: Int) -> Bool

@external(erlang, "albedo_mcp_client_test_support", "http_await_closed")
fn http_await_closed(fake: Pid, timeout_ms: Int) -> Bool

@external(erlang, "albedo_mcp_client_test_support", "http_stop")
fn http_stop(fake: Pid) -> Nil

fn gate_owner() -> #(Pid, Subject(Nil)) {
  let ready = process.new_subject()
  let owner =
    process.spawn_unlinked(fn() {
      let gate = process.new_subject()
      process.send(ready, gate)
      let _ = process.receive_forever(gate)
      Nil
    })
  let assert Ok(gate) = process.receive(ready, 5000)
  #(owner, gate)
}

fn await_down(pid: Pid) -> Nil {
  let monitor = process.monitor(pid)
  let assert Ok(Nil) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(5000)
  Nil
}

fn dead_owner() -> Pid {
  let pid = process.spawn_unlinked(fn() { Nil })
  await_down(pid)
  pid
}

fn receive_within(subject: Subject(a), timeout_ms: Int) -> Result(a, Nil) {
  process.receive(subject, timeout_ms)
}

pub fn dead_owner_opens_nothing_test() -> Nil {
  let #(transport, dir, _closed, _pid_file) = stdio_transport("modern", "")
  let owner = dead_owner()
  client.start(transport, 5000, owner) |> should.be_error
  file_exists(dir <> "/seen") |> should.be_false
  file_exists(dir <> "/server-pid") |> should.be_false
}

pub fn owner_killed_before_start_completes_test() -> Nil {
  let #(transport, _dir, closed, pid_file) = stdio_transport("silent", "")
  let #(owner, _gate) = gate_owner()
  let ready = process.new_subject()
  let results = process.new_subject()
  process.spawn_unlinked(fn() {
    process.send(ready, Nil)
    process.send(results, client.start(transport, 10_000, owner))
  })
  let assert Ok(Nil) = receive_within(ready, 5000)
  wait_file(pid_file, 5000) |> should.be_true
  process.kill(owner)
  await_down(owner)
  let assert Ok(Error(_)) = receive_within(results, 8000)
  wait_file(closed, 8000) |> should.be_true
}

pub fn owner_exits_normally_after_start_closes_port_test() -> Nil {
  let #(transport, _dir, closed, _pid_file) = stdio_transport("", "")
  let #(owner, gate) = gate_owner()
  let assert Ok(started) = client.start(transport, 10_000, owner)
  let client_pid = client.pid(started)
  port_count(client_pid) |> should.equal(1)
  process.send(gate, Nil)
  await_down(owner)
  await_down(client_pid)
  port_count(client_pid) |> should.equal(0)
  wait_file(closed, 5000) |> should.be_true
}

pub fn owner_killed_after_start_closes_port_test() -> Nil {
  let #(transport, _dir, closed, _pid_file) = stdio_transport("", "")
  let #(owner, _gate) = gate_owner()
  let assert Ok(started) = client.start(transport, 10_000, owner)
  let client_pid = client.pid(started)
  port_count(client_pid) |> should.equal(1)
  process.kill(owner)
  await_down(owner)
  await_down(client_pid)
  port_count(client_pid) |> should.equal(0)
  wait_file(closed, 5000) |> should.be_true
}

pub fn transfer_then_old_owner_exits_client_survives_test() -> Nil {
  let #(transport, _dir, _closed, _pid_file) = stdio_transport("", "")
  let #(old_owner, old_gate) = gate_owner()
  let #(new_owner, new_gate) = gate_owner()
  let assert Ok(started) = client.start(transport, 10_000, old_owner)
  client.transfer(started, new_owner) |> should.equal(Ok(Nil))
  process.send(old_gate, Nil)
  await_down(old_owner)
  process.is_alive(client.pid(started)) |> should.be_true
  client.request(started, "tools/list", "{}", 5000) |> should.be_ok
  process.send(new_gate, Nil)
  await_down(client.pid(started))
}

pub fn transfer_to_dead_owner_keeps_old_owner_test() -> Nil {
  let #(transport, _dir, _closed, _pid_file) = stdio_transport("", "")
  let #(owner, gate) = gate_owner()
  let assert Ok(started) = client.start(transport, 10_000, owner)
  client.transfer(started, dead_owner()) |> should.equal(Error(Nil))
  process.is_alive(client.pid(started)) |> should.be_true
  client.request(started, "tools/list", "{}", 5000) |> should.be_ok
  process.send(gate, Nil)
  await_down(owner)
  await_down(client.pid(started))
}

pub fn transfer_to_gone_client_is_error_test() -> Nil {
  let #(transport, _dir, _closed, _pid_file) = stdio_transport("", "")
  let #(owner, gate) = gate_owner()
  let #(other, other_gate) = gate_owner()
  let assert Ok(started) = client.start(transport, 10_000, owner)
  client.close(started)
  await_down(client.pid(started))
  client.transfer(started, other) |> should.equal(Error(Nil))
  process.send(gate, Nil)
  process.send(other_gate, Nil)
  await_down(owner)
  await_down(other)
}

pub fn pending_request_fails_on_owner_death_test() -> Nil {
  let #(transport, _dir, _closed, _pid_file) = stdio_transport("silent", "")
  let #(owner, _gate) = gate_owner()
  let assert Ok(started) = client.start(transport, 10_000, owner)
  let results = process.new_subject()
  process.spawn_unlinked(fn() {
    process.send(
      results,
      client.request(started, "resources/list", "{}", 30_000),
    )
  })
  process.kill(owner)
  let assert Ok(Error(client.Lost(_))) = receive_within(results, 8000)
  await_down(client.pid(started))
}

pub fn http_workers_die_with_client_test() -> Nil {
  let fake = start_http_fake()
  let #(owner, _gate) = gate_owner()
  let assert Ok(started) = client.start(http_transport(fake), 10_000, owner)
  http_hold_calls(fake)
  let results: Subject(Result(Dynamic, client.Failure)) = process.new_subject()
  process.spawn_unlinked(fn() {
    process.send(
      results,
      client.request(
        started,
        "tools/call",
        "{\"name\":\"echo\",\"arguments\":{\"message\":\"x\"}}",
        30_000,
      ),
    )
  })
  http_await_held(fake, 8000) |> should.be_true
  process.kill(owner)
  let assert Ok(Error(client.Lost(_))) = receive_within(results, 8000)
  await_down(client.pid(started))
  http_await_closed(fake, 8000) |> should.be_true
  http_stop(fake)
}

@external(erlang, "albedo_mcp_client_test_support", "anonymous_workers")
fn anonymous_workers() -> Bool

pub fn completed_http_replies_retire_workers_and_pending_replies_close_test() -> Nil {
  anonymous_workers() |> should.be_true
}
