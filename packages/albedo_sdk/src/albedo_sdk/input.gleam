//// The one way an extension or a daemon module gives a session's model
//// something to read. Describe the input and post it: it waits in the
//// session's inbox in order, the session hears of it once it commits, and it
//// reaches the model as `delivery` says. How it is stored, ordered and read is
//// the inbox's business, not the producer's.
////
//// The inbox belongs to the daemon. The host hands its operations to each
//// extension as an `Inbox` in the context of the call.

import albedo_model
import albedo_sdk/letter.{type Delivery, type Kind}
import albedo_sdk/storage
import sqlight

/// Maximum UTF-8 byte size of a posted inbox body.
pub const max_body_bytes = 1_048_576

pub type From {
  /// The person the session works for.
  Person
  /// Another agent session.
  Agent(session: String, name: String)
  /// Someone outside the daemon, such as a webhook's sender or a Discord
  /// user, named as they will be shown.
  Outside(name: String)
  /// The daemon or an extension; `origin` labels it in the transcript.
  Daemon(origin: String)
}

pub type Key {
  Unkeyed
  /// The input is posted once: posting it again with the same key, even
  /// after it was read or dropped, stores nothing. Keys are global, so make
  /// one from an id that already is (a delivery id, a command id).
  Once(String)
  /// Posted once under `key`, as `Once`, and filed under `under`: a
  /// producer's own grouping, such as a webhook's hook. `mail.undelivered_in`
  /// and `mail.delivered_in` page the letters filed under one grouping.
  Filed(key: String, under: String)
  /// A newer input under the same key replaces the one still waiting.
  Latest(String)
}

/// Why an input was not posted.
pub type Refused {
  /// The session already holds as many waiting inputs as its inbox keeps.
  Full
  Failed(String)
}

pub fn refused_text(refused: Refused) -> String {
  case refused {
    Full -> "the session's inbox is full"
    Failed(reason) -> reason
  }
}

pub type Input {
  Input(
    to: String,
    from: From,
    kind: Kind,
    /// What the model reads.
    text: String,
    /// What the transcript and the queue show.
    display: String,
    delivery: Delivery,
    key: Key,
  )
}

/// A note from `origin` that rides with the session's next turn, or joins a
/// running one at its next step, and never starts one. `display` is the line
/// people see for it.
pub fn note(
  to: String,
  origin: String,
  display: String,
  text: String,
) -> Input {
  Input(
    to,
    Daemon(origin),
    letter.Note,
    text,
    display,
    letter.NextTurn,
    Unkeyed,
  )
}

/// One isolated external event carrying model-readable images and a replay key.
pub type ImageEvent {
  ImageEvent(
    to: String,
    sender: String,
    key: String,
    text: String,
    display: String,
    images: List(albedo_model.Image),
  )
}

pub const event_hold_max_ms = 7000

pub type EventHold {
  /// a sent message ends the typing hold for its group.
  Debounce(milliseconds: Int)
  /// typing cannot reopen a window that already closed.
  Typing
}

/// The daemon's inbox, which the host hands an extension in the context of
/// each call that may post: `extension.Setup`, `extension.Startup`,
/// `extension.Daemon`, `extension.Preparation` and `host.Context`. Only the
/// daemon builds one. Call its operations as fields, for example
/// `daemon.inbox.post(daemon.storage, input)`.
pub type Inbox {
  Inbox(
    /// Create or upgrade the daemon-owned inbox tables during installation,
    /// for an extension whose own tables refer to them. Database errors
    /// propagate.
    initialise: fn(storage.Storage) -> Result(Nil, String),
    /// Posts an input in a transaction of its own; Ok(False) when a `Once`
    /// key was posted already.
    post: fn(storage.Storage, Input) -> Result(Bool, Refused),
    /// `post` inside the caller's transaction, so the input is stored with
    /// the caller's own records or not at all. The session hears of it once
    /// that transaction commits.
    post_in: fn(sqlight.Connection, Input) -> Result(Bool, Refused),
    post_image_event_in: fn(sqlight.Connection, ImageEvent) ->
      Result(Bool, Refused),
    /// set debounce in the posting transaction. typing only extends a hold, never posts an event.
    defer_events_in: fn(sqlight.Connection, String, String, EventHold) ->
      Result(Nil, String),
    /// Takes the input posted under a key (the third argument) out of a
    /// session's (the second) queue while it still waits; Ok(False) when it
    /// was read or dropped already, or never posted.
    withdraw: fn(storage.Storage, String, String) -> Result(Bool, String),
    /// Which of the inputs posted under the given keys still wait in a
    /// session's queue.
    waiting: fn(storage.Storage, String, List(String)) ->
      Result(List(String), String),
  )
}
