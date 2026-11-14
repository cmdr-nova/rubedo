//// The one way an extension or a daemon module gives a session's model
//// something to read. Describe the input and post it: it waits in the
//// session's inbox in order, the session hears of it once it commits, and it
//// reaches the model as `delivery` says. How it is stored, ordered and read is
//// the inbox's business, not the producer's.

import albedo/daemon/mail
import albedo/daemon/store
import albedo/daemon/usage
import albedo/harness/sdk/letter.{type Delivery, type Kind, Letter}
import gleam/bool
import gleam/option.{None, Some}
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
  use _ <- result.try(
    mail.check(input.text, None, input.to) |> result.map_error(Failed),
  )
  let id = case input.key {
    Once(key) -> key
    _ -> mail.new_id()
  }
  use posted <- result.try(
    case input.key {
      Once(key) -> mail.exists(connection, key)
      _ -> Ok(False)
    }
    |> result.map_error(Failed),
  )
  use <- bool.guard(posted, Ok(False))
  let #(sender, sender_name) = case input.from {
    Person -> #(None, "you")
    Agent(session, name) -> #(Some(session), name)
    Outside(name) -> #(None, name)
    Daemon(origin) -> #(None, origin)
  }
  let latest = case input.key {
    Latest(key) -> Some(key)
    _ -> None
  }
  let display = case input.display == input.text {
    True -> None
    False -> Some(input.display)
  }
  use stored <- result.try(
    mail.put(
      connection,
      Letter(
        id,
        input.to,
        sender,
        sender_name,
        input.kind,
        input.text,
        usage.now(),
      ),
      mail.Stored(display, None, input.delivery, latest, False),
    )
    |> result.map_error(Failed),
  )
  case stored {
    True -> Ok(True)
    False -> Error(Full)
  }
}

/// Takes the input posted under `key` out of `to`'s queue while it still
/// waits; Ok(False) when it was read or dropped already, or never posted.
pub fn withdraw(
  db: store.Store,
  to: String,
  key: String,
) -> Result(Bool, String) {
  store.query(db, mail.withdraw_in(_, to, key))
}
