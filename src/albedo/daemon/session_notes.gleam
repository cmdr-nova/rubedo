//// Notes the daemon leaves in a session's transcript without starting a
//// turn. A loaded session's actor appends its own, so its cached history and
//// its clients see the note at once; for one not loaded the row is written
//// here, where its next load reads it.

import albedo/daemon/bus
import albedo/daemon/conversation
import albedo/daemon/store
import gleam/erlang/atom.{type Atom}
import gleam/result

/// What the session's registered closure answers.
pub type Outcome {
  Appended
  Unregistered
  Failed(String)
}

/// Called by a session actor as it starts: `append` records one note.
pub fn register(session: String, append: fn(String) -> Outcome) -> Nil {
  registry_register(table(), session, append)
}

pub fn forget(session: String) -> Nil {
  registry_forget(table(), session)
}

/// Appends `text` as a note to `session`'s transcript.
pub fn record(
  ledger: store.Store,
  session: String,
  text: String,
) -> Result(Nil, String) {
  case
    registry_call(
      table(),
      session,
      1,
      [text],
      Unregistered,
      Failed("the session stopped"),
    )
  {
    Appended -> Ok(Nil)
    Failed(reason) -> Error(reason)
    Unregistered -> {
      use _ <- result.map(conversation.append_note(ledger, session, text))
      bus.invalidate(["/sessions/" <> session], [session], False)
    }
  }
}

fn table() -> Atom {
  atom.create("albedo_session_notes")
}

@external(erlang, "albedo_registry", "register")
fn registry_register(
  table: Atom,
  session: String,
  append: fn(String) -> Outcome,
) -> Nil

@external(erlang, "albedo_registry", "forget")
fn registry_forget(table: Atom, session: String) -> Nil

@external(erlang, "albedo_registry", "call")
fn registry_call(
  table: Atom,
  session: String,
  arity: Int,
  arguments: List(String),
  missing: Outcome,
  crashed: Outcome,
) -> Outcome
