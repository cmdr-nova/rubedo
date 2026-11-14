//// Canonical extension-facing values, shared by daemon persistence and SDK operations.

import gleam/json
import gleam/option.{type Option}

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
  /// A signed HTTP delivery: outside data, not instructions. It waits for the
  /// recipient's running turn to end.
  Webhook
  /// A message from an extension's outside channel, such as a Discord DM or
  /// channel post, in the text its producer wrote. `delivery` says whether it
  /// reaches a running turn after the current tool call or waits for the turn
  /// to end.
  Event(delivery: Delivery)
  /// A person's input, stored whole with its attachments: the inbox row's id
  /// is also its operation receipt's.
  Input(form: InputForm)
}

pub type InputForm {
  /// A typed message, or a skill or command activation.
  Typed
  /// A request to continue the unfinished task.
  Continued
  /// An editor prompt through ACP, which takes a turn of its own.
  Editor
}

/// When an event reaches a session. A resting session starts a turn for the
/// first two; one that only rides along waits for something else to start it.
pub type Delivery {
  /// Steers the running turn after its current tool call, like a letter
  /// between agents.
  AfterTool
  /// Waits for the running turn to end, then starts the next one together
  /// with whatever else waited.
  AfterTurn
  /// Rides with the next turn, whatever starts it, and never starts one.
  WithNextTurn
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
    Answer(True) -> "unreviewed"
    Webhook -> "webhook"
    Event(AfterTool) -> "event_tool"
    Event(AfterTurn) -> "event_turn"
    Event(WithNextTurn) -> "event_next"
    Input(Typed) -> "chat"
    Input(Continued) -> "continue"
    Input(Editor) -> "acp"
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
    "event_tool" -> Ok(Event(AfterTool))
    "event_turn" -> Ok(Event(AfterTurn))
    "event_next" -> Ok(Event(WithNextTurn))
    "chat" -> Ok(Input(Typed))
    "continue" -> Ok(Input(Continued))
    "acp" -> Ok(Input(Editor))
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
