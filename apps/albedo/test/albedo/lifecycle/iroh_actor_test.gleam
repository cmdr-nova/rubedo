//// The pairing actor applies a management operation from a paired app only
//// while that app is still paired and its helper credential is still
//// current. The HTTP layer checks both when the request arrives, but a revoke
//// or a disable can land in the actor's mailbox before the operation does,
//// and an invitation request can wait for the helper to become ready. These
//// cases drive the real actor with a stand-in helper: `cat`, which runs until
//// its input closes, under credentials the test reads back.

import albedo/lifecycle/iroh.{type Caller, type Message, Local, Paired}
import albedo/lifecycle/pairing
import albedo/refusal.{type Refusal}
import albedo/storage/iroh_grants.{Grants}
import albedo_bytes/ids
import albedo_clock
import albedo_ports
import gleam/dict
import gleam/erlang/process.{type Subject}
import gleam/option.{type Option, None}
import gleam/result

const phone = "aaaaaaaa00000000000000000000000000000000000000000000000000000000"

const laptop = "bbbbbbbb11111111111111111111111111111111111111111111111111111111"

const endpoint_id =
  "cccccccc22222222222222222222222222222222222222222222222222222222"

const relay = "https://relay.example/"

type Harness {
  Harness(owner: Subject(Message), started: Subject(String))
}

fn harness() -> Harness {
  let started = process.new_subject()
  let effects =
    iroh.Effects(
      find: fn() { albedo_ports.find_executable("cat") },
      spawn: fn(binary, _relay) {
        let credential = "helper-" <> ids.random_url(8)
        use port <- result.map(
          albedo_ports.start(binary, [
            albedo_ports.UseStdio,
            albedo_ports.ExitStatus,
          ])
          |> result.replace_error(Nil),
        )
        process.send(started, credential)
        #(port, credential)
      },
      load: fn() { Ok(Grants(False, dict.new(), [], None, None)) },
      save: fn(_) { Ok(Nil) },
    )
  let name = process.new_name("iroh_actor_test")
  let assert Ok(_) = iroh.start(effects, name)
  Harness(process.named_subject(name), started)
}

/// The credential of the helper the actor started next.
fn next_helper(harness: Harness) -> String {
  let assert Ok(credential) = process.receive(harness.started, 1000)
  credential
}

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
  let assert Ok(outcome) = process.receive(reply, 2000)
  outcome
}

/// Pairs `signer` through a local invitation and returns the credential of
/// the helper that is now ready, with the invitation's code.
fn paired(harness: Harness, signer: String) -> #(String, String) {
  let reply = send_invite(harness, Local)
  let credential = next_helper(harness)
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
  #(credential, invitation.code)
}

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
  let harness = harness()
  let #(credential, used) = paired(harness, phone)
  let caller = Paired(phone, credential)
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
  let harness = harness()
  let #(credential, _) = paired(harness, phone)
  let assert Ok(Nil) = iroh.call(harness.owner, iroh.Disable(Local, _))
  assert !enabled(harness)
  assert code(answer(send_invite(harness, Paired(phone, credential))))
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
  let harness = harness()
  let _ = paired(harness, phone)
  // A relay move restarts the helper, so the next invitation has to wait.
  let assert Ok(listing) = iroh.call(harness.owner, iroh.ListBrowsers(Local, _))
  let assert Ok(_) =
    iroh.call(harness.owner, iroh.Configure(
      Local,
      pairing.addresses_tag(listing.addresses),
      pairing.Keep,
      pairing.Set("https://moved.example/"),
      _,
    ))
  let credential = next_helper(harness)
  let reply = send_invite(harness, Paired(phone, credential))
  let assert Ok(Nil) = iroh.call(harness.owner, iroh.Revoke(Local, phone, _))
  ready(harness, credential)
  assert code(answer(reply)) == option.Some("iroh_browser_forbidden")
}
