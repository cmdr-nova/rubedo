//// Canonical extension-facing values, shared by daemon persistence and SDK operations.

import albedo_bytes/scalars
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

/// Loads this module, whose code names the constructors a submission's letter
/// kinds hold: loading it creates their atoms, which a safe `binary_to_term` of
/// a persisted term needs (robot-docs/migrations.md, "Persisted terms"). A
/// decoder calls it before decoding, so a rename breaks the build instead of
/// the decode.
pub fn preload() -> Nil {
  Nil
}

pub type Kind {
  /// The brief a parent hands a child it spawned.
  Task
  /// A request that must be answered by the recipient.
  RequestLetter
  /// Anything one agent says to another.
  Message
  /// A child's answer. `unreviewed` marks one the daemon forwarded because the
  /// child's run ended without replying.
  Answer(unreviewed: Bool)
  /// A child's run that stopped on an error before it replied: `agent` names
  /// the child for its parent, and `reason` says why. Stored as an unreviewed
  /// answer with the reason beside it.
  Stopped(agent: String, reason: StopReason)
  /// A signed HTTP delivery: outside data, not instructions. It waits for the
  /// recipient's running turn to end.
  Webhook
  /// A message from an extension's outside channel, such as a Discord DM or
  /// channel post, in the text its producer wrote.
  Event
  /// A person's input, stored whole with its attachments: the inbox row's id
  /// is also its operation receipt's.
  Input(form: InputForm)
  /// Something the daemon or an extension tells the agent: a work ledger
  /// change, the kernel's state, a restart. `sender_name` is its origin.
  Note
  /// A finished background job or cell whose result nobody read.
  Job
}

/// Why a child's run stopped, in the terms its parent reads.
pub type StopReason {
  QuotaSpent
  RateLimited
  CredentialRefused
  TimedOut
  ProviderUnavailable
  /// Any other error, in a line of its own words.
  Errored(detail: String)
}

/// A stop reason's stored name, and its detail for `Errored`.
pub fn stop_name(reason: StopReason) -> #(String, Option(String)) {
  case reason {
    QuotaSpent -> #("quota", None)
    RateLimited -> #("rate_limit", None)
    CredentialRefused -> #("credential", None)
    TimedOut -> #("timeout", None)
    ProviderUnavailable -> #("unavailable", None)
    Errored(detail) -> #("error", Some(detail))
  }
}

pub fn parse_stop(
  name: String,
  detail: Option(String),
) -> Result(StopReason, Nil) {
  case name {
    "quota" -> Ok(QuotaSpent)
    "rate_limit" -> Ok(RateLimited)
    "credential" -> Ok(CredentialRefused)
    "timeout" -> Ok(TimedOut)
    "unavailable" -> Ok(ProviderUnavailable)
    "error" -> Ok(Errored(option.unwrap(detail, "")))
    _ -> Error(Nil)
  }
}

pub type InputForm {
  /// A typed message, or a skill or command activation.
  Typed
  /// A request to continue the unfinished task.
  Continued
  /// An editor prompt through ACP, which takes a turn of its own.
  Editor
  /// A finished shell command's receipt: it joins a running turn at its next
  /// step, and while the session rests it is written at once, without a turn.
  Shelled
}

/// When a waiting row reaches its session. A resting session starts a turn
/// for the first three.
pub type Delivery {
  /// Joins a running turn at its next step.
  Steer
  /// Waits for the running turn to end, then starts the next one together
  /// with whatever else waited.
  AfterTurn
  /// Takes a turn of its own, after the running one.
  Alone
  /// Joins a running turn at its next step, or rides with the next turn
  /// something else starts; it never starts one.
  NextTurn
  /// Joins a running turn at its next step; a resting session writes it into
  /// its transcript at once, without a turn.
  Attach
}

/// Its stored name, which the queue shows.
pub fn delivery_name(delivery: Delivery) -> String {
  case delivery {
    Steer -> "steer"
    AfterTurn -> "wait"
    Alone -> "alone"
    NextTurn -> "next_turn"
    Attach -> "attach"
  }
}

pub fn parse_delivery(name: String) -> Result(Delivery, Nil) {
  case name {
    "steer" -> Ok(Steer)
    "wait" -> Ok(AfterTurn)
    "alone" -> Ok(Alone)
    "next_turn" -> Ok(NextTurn)
    "attach" -> Ok(Attach)
    _ -> Error(Nil)
  }
}

/// How a row of this kind reaches its session unless its producer says
/// otherwise.
pub fn default_delivery(kind: Kind) -> Delivery {
  case kind {
    Webhook -> AfterTurn
    Input(Editor) -> Alone
    Input(Shelled) -> Attach
    Note -> NextTurn
    _ -> Steer
  }
}

/// Whether a letter comes from outside the agents: a webhook's sender or an
/// extension's channel.
pub fn is_external(kind: Kind) -> Bool {
  case kind {
    Webhook | Event -> True
    _ -> False
  }
}

/// Whether a letter is a child's answer.
pub fn is_answer(kind: Kind) -> Bool {
  case kind {
    Answer(_) | Stopped(..) -> True
    _ -> False
  }
}

/// Whether an agent's letter is worth telling someone who looked away:
/// what an agent says or answers, not a brief or a request.
pub fn notifies(kind: Kind) -> Bool {
  case kind {
    Message | Answer(_) | Stopped(..) -> True
    _ -> False
  }
}

pub type Letter {
  Letter(
    id: String,
    recipient: String,
    /// The sending session; None for senders outside the daemon.
    sender: Option(String),
    /// How the recipient sees the sender: an agent's name, a hook's name.
    sender_name: String,
    kind: Kind,
    body: String,
    created_at: Int,
  )
}

pub type Receipt {
  Receipt(
    id: String,
    recipient: String,
    name: String,
    status: String,
    /// Where a letter for another daemon waits (`forwarding_text`).
    forwarding: Option(String),
  )
}

/// Encode a letter kind to its persisted name, including delivery timing
/// for events and the unreviewed flag for answers.
pub fn kind_name(kind: Kind) -> String {
  case kind {
    Task -> "task"
    RequestLetter -> "request"
    Message -> "message"
    Answer(False) -> "result"
    Answer(True) | Stopped(..) -> "unreviewed"
    Webhook -> "webhook"
    Event -> "event"
    Note -> "note"
    Job -> "job"
    Input(Typed) -> "chat"
    Input(Continued) -> "continue"
    Input(Editor) -> "acp"
    Input(Shelled) -> "shell"
  }
}

/// Decode a persisted letter kind. Unknown names return `Error(Nil)`.
pub fn parse_kind(name: String) -> Result(Kind, Nil) {
  case name {
    "task" -> Ok(Task)
    "request" -> Ok(RequestLetter)
    "message" -> Ok(Message)
    "result" -> Ok(Answer(False))
    "unreviewed" -> Ok(Answer(True))
    "webhook" -> Ok(Webhook)
    "event" -> Ok(Event)
    "note" -> Ok(Note)
    "job" -> Ok(Job)
    "chat" -> Ok(Input(Typed))
    "continue" -> Ok(Input(Continued))
    "acp" -> Ok(Input(Editor))
    "shell" -> Ok(Input(Shelled))
    _ -> Error(Nil)
  }
}

/// Encode a delivery receipt with id, to, name, status, and nullable forwarding.
/// This reports admission or forwarding state, not proof the recipient replied.
pub fn receipt_json(receipt: Receipt) -> json.Json {
  json.object([
    #("id", json.string(receipt.id)),
    #("to", json.string(receipt.recipient)),
    #("name", json.string(receipt.name)),
    #("status", json.string(receipt.status)),
    #("forwarding", json.nullable(receipt.forwarding, json.string)),
  ])
}

/// The tags that frame what a model reads: `<event>`, `<mail>` and
/// `<answers>`.
const envelopes = ["event", "mail", "answers"]

/// `body` as it may stand inside an envelope: a closing tag of an envelope, in
/// any case or spacing, reads `<\/event>` and an opening one `&lt;event`, so the
/// text cannot end its block or start one of its own. Other tags, `<events>`
/// among them, stay as written.
pub fn enclosed(body: String) -> String {
  case string.split(body, "<") {
    [] -> body
    [first, ..rest] ->
      list.fold(rest, first, fn(text, piece) {
        case envelope_tag(piece), piece {
          False, _ -> text <> "<" <> piece
          True, "/" <> _ -> text <> "<\\" <> piece
          True, _ -> text <> "&lt;" <> piece
        }
      })
  }
}

/// Whether the text after a `<` names an envelope, with or without a `/`.
fn envelope_tag(piece: String) -> Bool {
  let name = case string.trim_start(piece) {
    "/" <> rest -> string.trim_start(rest)
    rest -> rest
  }
  let head = string.lowercase(scalars.take(name, 8))
  list.any(envelopes, fn(envelope) {
    string.starts_with(head, envelope)
    && !name_continues(scalars.drop(head, scalars.length(envelope)))
  })
}

/// Whether `rest` goes on with a character a tag name may hold.
fn name_continues(rest: String) -> Bool {
  case string.first(rest) {
    Error(_) -> False
    Ok(char) ->
      string.contains("-_:.0123456789", char)
      || string.lowercase(char) != string.uppercase(char)
  }
}
