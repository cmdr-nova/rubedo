//// Runtime-lifetime reservations made before producer payloads are copied.

import gleam/erlang/process

pub type Pool

pub type Ticket

pub type Class {
  Preparation
  Observation
  Lifecycle
  Control
}

pub type Refusal {
  Overloaded
  PayloadTooLarge
  OwnerStopped
  InvalidRequest
}

@external(erlang, "albedo_runtime_admission", "start")
pub fn start(
  owner: process.Subject(a),
  envelope: fn(Ticket, a) -> a,
  cancel: fn(Ticket) -> a,
) -> Pool

/// The native owner forwards `message` only after reserving bounded storage.
@external(erlang, "albedo_runtime_admission", "submit")
pub fn submit(
  pool: Pool,
  class: Class,
  id: String,
  message: fn(Ticket) -> a,
  failed: fn(String) -> Nil,
) -> Result(Ticket, Refusal)

/// Success/failure and cancellation race for one delivery. Cancelled active
/// requests retain their reservation until the runtime finishes or withdraws it.
@external(erlang, "albedo_runtime_admission", "complete")
pub fn complete(ticket: Ticket, deliver: fn() -> Nil) -> Nil

@external(erlang, "albedo_runtime_admission", "cancel")
pub fn cancel(ticket: Ticket) -> Nil

@external(erlang, "albedo_runtime_admission", "live")
pub fn live(ticket: Ticket) -> Bool

@external(erlang, "albedo_runtime_admission", "release")
pub fn release(ticket: Ticket) -> Nil

@external(erlang, "albedo_runtime_admission", "bind")
pub fn bind(ticket: Ticket, id: String, generation: a) -> Nil

@external(erlang, "albedo_runtime_admission", "snapshot")
pub fn snapshot(pool: Pool) -> String

@external(erlang, "albedo_runtime_admission", "retained")
pub fn retained(ticket: Ticket) -> Bool

/// A finite, alias-backed wait. Timeout withdraws the requester.
@external(erlang, "albedo_runtime_admission", "call_subject")
pub fn call(
  pool: Pool,
  class: Class,
  id: String,
  message: fn(process.Subject(a)) -> b,
  timeout: Int,
  failed: fn(String) -> a,
) -> a

pub type Cleanup {
  Reset
  Forget
}

/// Required cleanup is reserved against a resource's last admitted epoch,
/// separately from public waiter capacity. Equivalent requests coalesce only
/// until another preparation request for that session is admitted.
@external(erlang, "albedo_runtime_admission", "required")
pub fn required(
  pool: Pool,
  id: String,
  kind: Cleanup,
  message: fn() -> a,
) -> Nil

@external(erlang, "albedo_runtime_admission", "retain_resources")
pub fn retain_resources(pool: Pool, ids: List(String)) -> Nil

@external(erlang, "albedo_runtime_admission", "own")
pub fn own(pool: Pool, id: String) -> Nil

@external(erlang, "albedo_runtime_admission", "owner")
pub fn owner(pool: Pool) -> process.Pid

@external(erlang, "albedo_runtime_admission", "notice")
pub fn notice(pool: Pool, message: fn() -> a) -> Nil

@external(erlang, "albedo_runtime_admission", "running")
pub fn running(pool: Pool, id: String, generation: a) -> Nil

@external(erlang, "albedo_runtime_admission", "running_ticket")
pub fn running_ticket(ticket: Ticket) -> Nil

@external(erlang, "albedo_runtime_admission", "submit_subject")
pub fn submit_subject(
  pool: Pool,
  class: Class,
  id: String,
  message: fn(process.Subject(a)) -> b,
  timeout: Int,
  answer: fn(a) -> Nil,
  failed: fn(String) -> Nil,
) -> Result(Ticket, Refusal)

/// A finite cleanup credit precedes allocation and remains until publication
/// transfers ownership, or retirement confirms termination.
@external(erlang, "albedo_runtime_admission", "reserve_generation")
pub fn reserve_generation(pool: Pool, id: String, generation: a) -> Bool

@external(erlang, "albedo_runtime_admission", "release_generation")
pub fn release_generation(pool: Pool, generation: a) -> Nil

@external(erlang, "albedo_runtime_admission", "background")
pub fn background(pool: Pool, run: fn() -> Nil) -> Result(Ticket, Refusal)

@external(erlang, "albedo_runtime_admission", "unknown_generation")
pub fn unknown_generation(pool: Pool, generation: a) -> Nil
