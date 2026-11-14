//// The one way an extension or a daemon module gives a session's model
//// something to read. Describe the input and post it: it waits in the
//// session's inbox in order, the session hears of it once it commits, and it
//// reaches the model as `delivery` says. How it is stored, ordered and read is
//// the inbox's business, not the producer's.
////
//// The inbox belongs to the daemon. It serves its operations here as an
//// `Inbox` before any extension is installed, and every function below calls
//// through it on the caller's own connection.

import albedo/harness/sdk/letter.{type Delivery, type Kind}
import albedo/harness/sdk/store
import gleam/result
import sqlight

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

/// The daemon's inbox operations. Only the daemon builds one, and it serves
/// it once before extensions are installed. Each `_in` operation runs on the
/// connection it is given, so it commits or rolls back with the caller's own
/// records, and announces its change only after that commit.
pub type Inbox {
  Inbox(
    /// Create or upgrade the inbox tables.
    initialise: fn(store.Store) -> Result(Nil, String),
    post_in: fn(sqlight.Connection, Input) -> Result(Bool, Refused),
    withdraw_in: fn(sqlight.Connection, String, String) -> Result(Bool, String),
    /// Which of the given keys still wait for the session.
    waiting: fn(store.Store, String, List(String)) ->
      Result(List(String), String),
  )
}

/// Install the daemon's inbox. Serving the same inbox again changes nothing.
pub fn serve(inbox: Inbox) -> Nil {
  serve_port("inbox", inbox)
}

fn inbox() -> Result(Inbox, String) {
  served("inbox") |> result.replace_error("the inbox is unavailable")
}

/// Create or upgrade the daemon-owned inbox tables during installation, for
/// an extension whose own tables refer to them. Database errors propagate.
pub fn initialise(db: store.Store) -> Result(Nil, String) {
  use inbox <- result.try(inbox())
  inbox.initialise(db)
}

/// Posts `input`; Ok(False) when a `Once` key was posted already.
pub fn post(db: store.Store, input: Input) -> Result(Bool, Refused) {
  store.query(db, fn(connection) {
    store.transaction(connection, fn() {
      case post_in(connection, input) {
        Error(Failed(reason)) -> Error(reason)
        posted -> Ok(posted)
      }
    })
    |> result.map_error(Failed)
    |> result.flatten
  })
}

/// `post` inside the caller's transaction, so the input is stored with the
/// caller's own records or not at all. The session hears of it once that
/// transaction commits.
pub fn post_in(
  connection: sqlight.Connection,
  input: Input,
) -> Result(Bool, Refused) {
  use inbox <- result.try(inbox() |> result.map_error(Failed))
  inbox.post_in(connection, input)
}

/// Takes the input posted under `key` out of `to`'s queue while it still
/// waits; Ok(False) when it was read or dropped already, or never posted.
pub fn withdraw(
  db: store.Store,
  to: String,
  key: String,
) -> Result(Bool, String) {
  use inbox <- result.try(inbox())
  store.query(db, inbox.withdraw_in(_, to, key))
}

/// Which of the inputs posted under `keys` still wait in `to`'s queue.
pub fn waiting(
  db: store.Store,
  to: String,
  keys: List(String),
) -> Result(List(String), String) {
  use inbox <- result.try(inbox())
  inbox.waiting(db, to, keys)
}

@external(erlang, "albedo_sdk_ports", "serve")
fn serve_port(name: String, inbox: Inbox) -> Nil

@external(erlang, "albedo_sdk_ports", "served")
fn served(name: String) -> Result(Inbox, Nil)
