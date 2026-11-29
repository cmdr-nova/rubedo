//// The pairing actor applies a management operation from a paired app only
//// while that app is still paired and its helper credential is still
//// current. The HTTP layer checks both when the request arrives, but a revoke
//// or a disable can land in the actor's mailbox before the operation does,
//// and an invitation request can wait for the helper to become ready. These
//// cases drive the real actor with a stand-in helper: `cat`, which runs until
//// its input closes, under credentials the test reads back.
////
//// A disable or a relay move asked for by a paired app stops the helper that
//// carries the app's own connection. That helper retires: it admits no new
//// work, and the actor closes it only once it confirms it delivered the
//// answer, or after a deadline. A local caller's helper closes at once.
////
//// A revoke or a disable must also survive a crash once it is acknowledged.
//// A stand-in grants file lets a test fail the directory sync after the new
//// file is in place.

import albedo/http/http_iroh
import albedo/lifecycle/iroh.{type Caller, type Message, Local, Paired}
import albedo/lifecycle/pairing
import albedo/refusal.{type Refusal}
import albedo/storage/iroh_grants.{type Grants, Grants}
import albedo_bytes/ids
import albedo_clock
import albedo_ports
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/port.{type Port}
import gleam/erlang/process.{type Subject}
import gleam/http/request
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result

const phone = "aaaaaaaa00000000000000000000000000000000000000000000000000000000"

const laptop = "bbbbbbbb11111111111111111111111111111111111111111111111111111111"

const endpoint_id =
  "cccccccc22222222222222222222222222222222222222222222222222222222"

const relay = "https://relay.example/"

/// How long a test waits for something the actor is expected to do. The wait
/// ends as soon as it happens. Starting the stand-in helper took more than a
/// second once, while the full gate loaded every core.
const wait_ms = 15_000

type Harness {
  Harness(
    name: process.Name(Message),
    owner: Subject(Message),
    ingress: iroh.Ingress,
    started: Subject(Helper),
    disk: Subject(Disk),
    /// Each command line the actor wrote to a helper, with its port.
    commands: Subject(#(Port, String)),
  )
}

/// A stand-in helper the actor started.
type Helper {
  Helper(port: Port, credential: String, relay: String)
}

/// The stand-in grants file: what a reader sees, and whether a directory
/// sync fails.
type Disk {
  Save(Grants, Subject(Result(Nil, iroh_grants.SaveError)))
  Sync(Subject(Result(Nil, Nil)))
  FailSync(Bool)
  Visible(Subject(Grants))
  /// Makes the next save wait until the answered subject gets a message.
  /// The save sends to `entered` once it is waiting.
  Hold(entered: Subject(Nil), reply: Subject(Subject(Nil)))
}

type File {
  File(
    visible: Grants,
    fail_sync: Bool,
    hold: Option(#(Subject(Nil), Subject(Nil))),
  )
}

fn disk() -> Subject(Disk) {
  let assert Ok(started) =
    actor.new(File(Grants(False, dict.new(), [], None, None), False, None))
    |> actor.on_message(fn(file: File, message) {
      case message {
        Save(grants, reply) -> {
          case file.hold {
            Some(#(entered, release)) -> {
              process.send(entered, Nil)
              let _ = process.receive(release, 10_000)
              Nil
            }
            None -> Nil
          }
          process.send(reply, case file.fail_sync {
            True -> Error(iroh_grants.NotDurable)
            False -> Ok(Nil)
          })
          actor.continue(File(..file, visible: grants, hold: None))
        }
        Hold(entered, reply) -> {
          let release = process.new_subject()
          process.send(reply, release)
          actor.continue(File(..file, hold: Some(#(entered, release))))
        }
        Sync(reply) -> {
          process.send(reply, case file.fail_sync {
            True -> Error(Nil)
            False -> Ok(Nil)
          })
          actor.continue(file)
        }
        FailSync(fail) -> actor.continue(File(..file, fail_sync: fail))
        Visible(reply) -> {
          process.send(reply, file.visible)
          actor.continue(file)
        }
      }
    })
    |> actor.start
  started.data
}

fn harness() -> Harness {
  harness_with(5000)
}

fn harness_with(delivery_ms: Int) -> Harness {
  harness_loading(
    delivery_ms,
    iroh_grants.Loaded(Grants(False, dict.new(), [], None, None), True),
  )
}

fn harness_loading(delivery_ms: Int, loaded: iroh_grants.Loaded) -> Harness {
  let ingress = iroh.ingress("iroh_actor_test-" <> ids.random_url(8))
  let started = process.new_subject()
  let commands = process.new_subject()
  let disk = disk()
  let effects =
    iroh.Effects(
      find: fn() { albedo_ports.find_executable("cat") },
      spawn: fn(binary, relay) {
        let credential = "helper-" <> ids.random_url(8)
        use port <- result.map(
          albedo_ports.start(binary, [
            albedo_ports.UseStdio,
            albedo_ports.ExitStatus,
          ])
          |> result.replace_error(Nil),
        )
        process.send(started, Helper(port, credential, relay))
        #(port, credential)
      },
      load: fn() { Ok(loaded) },
      save: fn(grants) { process.call(disk, 15_000, Save(grants, _)) },
      sync: fn() { process.call(disk, wait_ms, Sync) },
      command: fn(port, line) { process.send(commands, #(port, line)) },
      delivery_ms:,
      ingress:,
    )
  let name = process.new_name("iroh_actor_test")
  let assert Ok(_) = iroh.start(effects, name)
  Harness(name, process.named_subject(name), ingress, started, disk, commands)
}

/// The credential of the helper the actor started next.
fn next_helper(harness: Harness) -> String {
  started(harness).credential
}

/// The helper the actor started next, once the actor has also published its
/// credential: the stand-in reports the start before the actor publishes.
fn started(harness: Harness) -> Helper {
  let assert Ok(helper) = process.receive(harness.started, wait_ms)
  settle(harness)
  helper
}

/// Runs `body` with `harness`, then stops the actor, which closes the
/// stand-in helpers it owns, and the stand-in disk. A failing test stops
/// them too, because both are linked to the test process.
fn with(harness: Harness, body: fn(Harness) -> Nil) -> Nil {
  body(harness)
  let assert Ok(actor) = process.named(harness.name)
  [actor, process.subject_owner(harness.disk) |> result.unwrap(actor)]
  |> list.each(fn(pid) {
    process.unlink(pid)
    process.kill(pid)
  })
}

/// Whether the helper behind `port` still runs: the actor closes its input
/// to stop it.
fn running(port: Port) -> Bool {
  port_info(port) != atom.to_dynamic(atom.create("undefined"))
}

@external(erlang, "erlang", "port_info")
fn port_info(port: Port) -> Dynamic

fn send_invite(
  harness: Harness,
  caller: Caller,
) -> Subject(Result(pairing.Invitation, Refusal)) {
  let reply = process.new_subject()
  process.send(harness.owner, iroh.Invite(caller, deadline(), None, reply))
  reply
}

fn deadline() -> Int {
  albedo_clock.monotonic_ms() + 10_000
}

fn ready(harness: Harness, credential: String) -> Nil {
  let assert Ok(Nil) =
    iroh.call(harness.owner, iroh.Ready(
      credential,
      pairing.Endpoint(endpoint_id, relay),
      _,
    ))
  Nil
}

fn answer(
  reply: Subject(Result(pairing.Invitation, Refusal)),
) -> Result(pairing.Invitation, Refusal) {
  let assert Ok(outcome) = process.receive(reply, wait_ms)
  outcome
}

/// Pairs `signer` through a local invitation and returns the helper that is
/// now ready, with the invitation's code.
fn paired(harness: Harness, signer: String) -> #(Helper, String) {
  let reply = send_invite(harness, Local)
  let helper = started(harness)
  let credential = helper.credential
  ready(harness, credential)
  let assert Ok(invitation) = answer(reply)
  let assert Ok(Nil) =
    iroh.call(harness.owner, iroh.Redeem(
      credential,
      invitation.code,
      signer,
      "phone",
      _,
    ))
  #(helper, invitation.code)
}

/// Waits until the actor has handled everything sent before.
fn settle(harness: Harness) -> Nil {
  let _ = iroh.call(harness.owner, iroh.ListBrowsers(Local, _))
  Nil
}

fn move_relay(harness: Harness, caller: Caller) -> pairing.Addresses {
  let assert Ok(listing) = iroh.call(harness.owner, iroh.ListBrowsers(Local, _))
  let assert Ok(configured) =
    iroh.call(harness.owner, iroh.Configure(
      caller,
      pairing.addresses_tag(listing.addresses),
      pairing.Keep,
      pairing.Set(moved),
      _,
    ))
  configured
}

const moved = "https://moved.example/"

fn enabled(harness: Harness) -> Bool {
  let assert Ok(listing) = iroh.call(harness.owner, iroh.ListBrowsers(Local, _))
  listing.enabled
}

fn code(outcome: Result(value, Refusal)) -> Option(String) {
  case outcome {
    Ok(_) -> None
    Error(reason) -> option.Some(refusal.failure(reason).code)
  }
}

pub fn a_paired_operation_admitted_before_a_revoke_is_refused_test() -> Nil {
  use harness <- with(harness())
  let #(Helper(credential:, ..), used) = paired(harness, phone)
  let caller = Paired(phone, credential, "7")
  // While paired, the app can manage pairing.
  assert iroh.call(harness.owner, iroh.Rename(caller, phone, "mine", _))
    == Ok(True)
  let assert Ok(Nil) = iroh.call(harness.owner, iroh.Revoke(Local, phone, _))
  // The request the HTTP layer already admitted now arrives.
  assert code(answer(send_invite(harness, caller)))
    == option.Some("iroh_browser_forbidden")
  assert code(iroh.call(harness.owner, iroh.Disable(caller, _)))
    == option.Some("iroh_browser_forbidden")
  assert enabled(harness)
  assert code(iroh.call(harness.owner, iroh.Rename(caller, laptop, "x", _)))
    == option.Some("iroh_browser_forbidden")
  // The used invitation is still the open one: no new invitation replaced it.
  assert iroh.call(harness.owner, iroh.Redeem(credential, used, laptop, "x", _))
    == Error(refusal.IrohInvitationUsed)
}

pub fn a_paired_invitation_after_a_disable_leaves_pairing_off_test() -> Nil {
  use harness <- with(harness())
  let #(Helper(credential:, ..), _) = paired(harness, phone)
  let assert Ok(Nil) = iroh.call(harness.owner, iroh.Disable(Local, _))
  assert !enabled(harness)
  assert code(answer(send_invite(harness, Paired(phone, credential, "7"))))
    == option.Some("authentication_required")
  assert !enabled(harness)
  // No helper started for the refused request.
  assert process.receive(harness.started, 100) == Error(Nil)
  // The computer can still turn pairing back on.
  let reply = send_invite(harness, Local)
  let credential = next_helper(harness)
  ready(harness, credential)
  let assert Ok(_) = answer(reply)
  assert enabled(harness)
}

pub fn a_revoke_while_an_invitation_waits_for_the_helper_refuses_it_test() -> Nil {
  use harness <- with(harness())
  let _ = paired(harness, phone)
  // A relay move restarts the helper, so the next invitation has to wait.
  let _ = move_relay(harness, Local)
  let credential = next_helper(harness)
  let reply = send_invite(harness, Paired(phone, credential, "7"))
  let assert Ok(Nil) = iroh.call(harness.owner, iroh.Revoke(Local, phone, _))
  ready(harness, credential)
  assert code(answer(reply)) == option.Some("iroh_browser_forbidden")
}

pub fn a_revoke_whose_directory_sync_fails_stays_in_force_test() -> Nil {
  use harness <- with(harness())
  let #(Helper(credential:, ..), _) = paired(harness, phone)
  process.send(harness.disk, FailSync(True))
  assert code(iroh.call(harness.owner, iroh.Revoke(Local, phone, _)))
    == option.Some("request_unavailable")
  // The new file is in place, and the revoke is in force now.
  let visible = process.call(harness.disk, 1000, Visible)
  assert !dict.has_key(visible.browsers, phone)
  assert visible.revoked == [phone]
  assert iroh.call(harness.owner, iroh.Authorize(credential, phone, _))
    == Error(refusal.IrohBrowserForbidden)
  // Nothing is acknowledged while the sync keeps failing, not even a retry
  // that finds the app already removed.
  assert code(iroh.call(harness.owner, iroh.Revoke(Local, phone, _)))
    == option.Some("request_unavailable")
  assert code(iroh.call(harness.owner, iroh.Rename(Local, laptop, "x", _)))
    == option.Some("request_unavailable")
  process.send(harness.disk, FailSync(False))
  assert iroh.call(harness.owner, iroh.Revoke(Local, phone, _)) == Ok(Nil)
  assert iroh.call(harness.owner, iroh.Authorize(credential, phone, _))
    == Error(refusal.IrohBrowserForbidden)
}

/// A grants file from before a restart, which already records `phone` as
/// removed. The save that wrote it may never have synced its directory.
fn loaded_after_a_revoke() -> iroh_grants.Loaded {
  iroh_grants.Loaded(Grants(True, dict.new(), [phone], None, None), False)
}

pub fn a_retried_revoke_after_a_restart_waits_for_the_directory_sync_test() -> Nil {
  use harness <- with(harness_loading(5000, loaded_after_a_revoke()))
  let _ = started(harness)
  process.send(harness.disk, FailSync(True))
  // The file already records the revoke, but nothing has synced its
  // directory since the restart, so the retry is not acknowledged.
  assert code(iroh.call(harness.owner, iroh.Revoke(Local, phone, _)))
    == option.Some("request_unavailable")
  process.send(harness.disk, FailSync(False))
  assert iroh.call(harness.owner, iroh.Revoke(Local, phone, _)) == Ok(Nil)
}

pub fn a_local_disable_closes_the_helper_while_the_sync_fails_test() -> Nil {
  use harness <- with(harness_loading(5000, loaded_after_a_revoke()))
  let helper = started(harness)
  process.send(harness.disk, FailSync(True))
  assert code(iroh.call(harness.owner, iroh.Disable(Local, _)))
    == option.Some("request_unavailable")
  assert !running(helper.port)
  assert !process.call(harness.disk, 1000, Visible).enabled
}

pub fn a_disable_whose_directory_sync_fails_stays_in_force_test() -> Nil {
  use harness <- with(harness())
  let #(Helper(credential:, ..), _) = paired(harness, phone)
  process.send(harness.disk, FailSync(True))
  assert code(iroh.call(harness.owner, iroh.Disable(Local, _)))
    == option.Some("request_unavailable")
  assert !process.call(harness.disk, 1000, Visible).enabled
  assert iroh.call(harness.owner, iroh.Authorize(credential, phone, _))
    == Error(refusal.IrohAuthenticationRequired)
  process.send(harness.disk, FailSync(False))
  assert iroh.call(harness.owner, iroh.Disable(Local, _)) == Ok(Nil)
  assert !enabled(harness)
}

pub fn a_paired_disable_keeps_the_helper_until_it_delivers_the_answer_test() -> Nil {
  use harness <- with(harness())
  let #(helper, _) = paired(harness, phone)
  let credential = helper.credential
  assert iroh.call(harness.owner, iroh.Disable(
      Paired(phone, credential, "7"),
      _,
    ))
    == Ok(Nil)
  // The helper heard which answer to deliver before the actor answered.
  assert process.receive(harness.commands, 0) == Ok(#(helper.port, "retire 7"))
  // `enabled` waits until the actor has published too.
  assert !enabled(harness)
  // The old credential admits no new work while the answer is delivered.
  assert iroh.call(harness.owner, iroh.Authorize(credential, phone, _))
    == Error(refusal.IrohAuthenticationRequired)
  assert !iroh.current(harness.ingress, credential)
  assert iroh.retiring(harness.ingress, credential)
  assert running(helper.port)
  // Only the retiring helper can confirm, and only for the request's stream.
  assert iroh.call(harness.owner, iroh.Delivered(credential, "8", _))
    == Error(refusal.IrohAuthenticationRequired)
  assert iroh.call(harness.owner, iroh.Delivered("helper-other", "7", _))
    == Error(refusal.IrohAuthenticationRequired)
  assert running(helper.port)
  // The computer turns pairing back on meanwhile. The next helper waits for
  // the retiring one, which still holds the state directory.
  let reply = send_invite(harness, Local)
  settle(harness)
  assert process.receive(harness.started, 100) == Error(Nil)
  assert iroh.call(harness.owner, iroh.Delivered(credential, "7", _)) == Ok(Nil)
  assert !running(helper.port)
  // The actor publishes after it answers.
  settle(harness)
  assert !iroh.retiring(harness.ingress, credential)
  assert iroh.call(harness.owner, iroh.Delivered(credential, "7", _))
    == Error(refusal.IrohAuthenticationRequired)
  let next = started(harness)
  ready(harness, next.credential)
  let assert Ok(_) = answer(reply)
  assert enabled(harness)
}

pub fn a_paired_relay_move_starts_the_new_helper_after_delivery_test() -> Nil {
  use harness <- with(harness())
  let #(helper, _) = paired(harness, phone)
  let addresses = move_relay(harness, Paired(phone, helper.credential, "3"))
  assert addresses.relay == moved
  assert process.receive(harness.commands, 0) == Ok(#(helper.port, "retire 3"))
  assert running(helper.port)
  assert process.receive(harness.started, 100) == Error(Nil)
  assert iroh.call(harness.owner, iroh.Delivered(helper.credential, "3", _))
    == Ok(Nil)
  assert !running(helper.port)
  assert started(harness).relay == moved
}

pub fn a_retiring_helper_that_never_confirms_closes_at_the_deadline_test() -> Nil {
  use harness <- with(harness_with(100))
  let #(helper, _) = paired(harness, phone)
  let _ = move_relay(harness, Paired(phone, helper.credential, "3"))
  assert started(harness).relay == moved
  assert !running(helper.port)
}

pub fn a_local_caller_closes_the_helper_at_once_test() -> Nil {
  use harness <- with(harness())
  let #(helper, _) = paired(harness, phone)
  let _ = move_relay(harness, Local)
  let next = started(harness)
  assert !running(helper.port)
  assert process.receive(harness.commands, 0) == Error(Nil)
  assert iroh.call(harness.owner, iroh.Disable(Local, _)) == Ok(Nil)
  assert !running(next.port)
}

pub fn a_local_disable_closes_a_helper_still_delivering_test() -> Nil {
  use harness <- with(harness())
  let #(helper, _) = paired(harness, phone)
  let paired_disable = iroh.Disable(Paired(phone, helper.credential, "7"), _)
  assert iroh.call(harness.owner, paired_disable) == Ok(Nil)
  assert running(helper.port)
  // Pairing is already off, and the computer's disable still stops the
  // helper that is delivering the paired app's answer.
  assert iroh.call(harness.owner, iroh.Disable(Local, _)) == Ok(Nil)
  assert !running(helper.port)
  settle(harness)
  assert !iroh.retiring(harness.ingress, helper.credential)
}

pub fn revoking_the_app_a_helper_delivers_to_closes_it_test() -> Nil {
  use harness <- with(harness())
  let #(helper, _) = paired(harness, phone)
  let paired_disable = iroh.Disable(Paired(phone, helper.credential, "7"), _)
  assert iroh.call(harness.owner, paired_disable) == Ok(Nil)
  // Removing another app leaves the delivery alone.
  assert iroh.call(harness.owner, iroh.Revoke(Local, laptop, _)) == Ok(Nil)
  assert running(helper.port)
  assert iroh.call(harness.owner, iroh.Revoke(Local, phone, _)) == Ok(Nil)
  assert !running(helper.port)
}

/// The number of messages waiting for the actor.
fn queued(harness: Harness) -> Int {
  let assert Ok(pid) = process.named(harness.name)
  let assert Ok(length) =
    decode.run(
      message_queue_len(pid, atom.create("message_queue_len")),
      decode.at([1], decode.int),
    )
  length
}

@external(erlang, "erlang", "process_info")
fn message_queue_len(pid: process.Pid, item: atom.Atom) -> Dynamic

fn forwarded_with(harness: Harness, credential: String) -> Result(Caller, Int) {
  request.new()
  |> request.set_header("authorization", "Bearer " <> credential)
  |> http_iroh.forwarded(harness.owner, harness.ingress, _, ["sessions"], phone)
  |> result.map_error(fn(reply) { reply.status })
}

pub fn a_wrong_credential_is_refused_without_waiting_for_a_busy_actor_test() -> Nil {
  use harness <- with(harness())
  let #(helper, _) = paired(harness, phone)
  assert iroh.current(harness.ingress, helper.credential)
  // The actor is busy in a grants write it cannot finish yet.
  let entered = process.new_subject()
  let release = process.call(harness.disk, 1000, Hold(entered, _))
  process.send(
    harness.owner,
    iroh.Rename(Local, phone, "held", process.new_subject()),
  )
  let assert Ok(Nil) = process.receive(entered, wait_ms)
  assert forwarded_with(harness, "helper-wrong") == Error(401)
  assert forwarded_with(harness, "") == Error(401)
  assert queued(harness) == 0
  // The current credential still goes to the actor, which decides.
  let answered = process.new_subject()
  process.spawn(fn() {
    process.send(answered, forwarded_with(harness, helper.credential))
  })
  settle_until(fn() { queued(harness) == 1 })
  assert process.receive(answered, 50) == Error(Nil)
  process.send(release, Nil)
  let assert Ok(Ok(Paired(signer: signer, ..))) =
    process.receive(answered, wait_ms)
  assert signer == phone
  // A relay move replaces the helper, and the old credential stops at once.
  let _ = move_relay(harness, Local)
  let next = started(harness)
  assert forwarded_with(harness, helper.credential) == Error(401)
  assert iroh.current(harness.ingress, next.credential)
  // Turning pairing off clears what ingress lets through.
  let assert Ok(Nil) = iroh.call(harness.owner, iroh.Disable(Local, _))
  settle(harness)
  assert !iroh.current(harness.ingress, next.credential)
}

/// Waits up to a second for `ready`.
fn settle_until(ready: fn() -> Bool) -> Nil {
  settle_loop(ready, 100)
}

fn settle_loop(ready: fn() -> Bool, tries: Int) -> Nil {
  case ready(), tries {
    True, _ -> Nil
    False, 0 -> panic as "the condition did not hold in time"
    False, _ -> {
      process.sleep(10)
      settle_loop(ready, tries - 1)
    }
  }
}
