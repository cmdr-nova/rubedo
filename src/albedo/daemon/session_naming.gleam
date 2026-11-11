//// Who named a session, and the model's own choice of name.
////
//// A session shows the person's name first, then the title its latest
//// message suggests. A name the model chose is that title, marked so later
//// messages leave it alone, which makes it a write the person's configuration
//// never sees: the etag a client holds stays valid while the model renames.

import albedo/daemon/bus
import albedo/daemon/conversation
import albedo/daemon/session_configuration as config
import albedo/daemon/session_state
import albedo/daemon/store
import albedo/harness/runtime
import albedo/text_scalars
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/result
import sqlight

/// Model-generated names are titles, not summaries.
const longest = 80

/// What names this session now, and what the model may do about it.
pub fn read(state: session_state.State(message)) -> Result(json.Json, String) {
  use #(current, by_model) <- result.map(
    store.snapshot(runtime.ledger(state.host), fn(db) {
      use current <- result.try(config.read_in(db, state.info.id))
      use by_model <- result.map(conversation.title_by_model_in(
        db,
        state.info.id,
      ))
      #(current, by_model)
    }),
  )
  let #(source, message) = case
    current.name,
    current.family.member != None || current.family.started_by != None,
    by_model
  {
    Some(_), _, _ -> #(
      "user",
      "the user named this session; leave their name alone",
    )
    None, True, _ -> #(
      "agent",
      "this session is an agent named by whoever started it; leave its name alone",
    )
    None, False, True -> #(
      "model",
      "you named this session; rename it with commands.rename(\"...\") when the work turns out to be something else",
    )
    None, False, False -> #(
      "automatic",
      "nobody named this session, so it shows the title its latest message suggests; name it with commands.rename(\"...\") once you know what it is for",
    )
  }
  json.object([
    #("name", json.string(config.display_name(current))),
    #("source", json.string(source)),
    #("message", json.string(message)),
  ])
}

/// The model names the session. A name the person gave, or one an agent got
/// from its parent, is never replaced.
pub fn suggest(
  state: session_state.State(message),
  raw: String,
) -> #(session_state.State(message), Result(json.Json, String)) {
  suggest_at(state, raw, None)
}

pub fn generated(
  state: session_state.State(message),
  raw: String,
  revision: Int,
) -> #(session_state.State(message), Result(json.Json, String)) {
  suggest_at(state, raw, Some(revision))
}

fn suggest_at(
  state: session_state.State(message),
  raw: String,
  expected: Option(Int),
) -> #(session_state.State(message), Result(json.Json, String)) {
  let saved = {
    use name <- result.try(valid(raw))
    store.query(runtime.ledger(state.host), fn(db) {
      store.transaction(db, fn() {
        use current <- result.try(config.read_in(db, state.info.id))
        use by_model <- result.try(conversation.title_by_model_in(
          db,
          state.info.id,
        ))
        use _ <- result.try(refuse_owned(current))
        use revision <- result.try(revision_in(db, state.info.id))
        use _ <- result.try(case expected {
          Some(wanted) if wanted != revision || by_model ->
            Error("a newer naming action superseded this title")
          _ -> Ok(Nil)
        })
        case by_model && current.automatic_name == name {
          True -> {
            use _ <- result.map(
              store.run(
                db,
                "UPDATE sessions SET naming_revision=naming_revision+1 WHERE id=?",
                [sqlight.text(state.info.id)],
              ),
            )
            #(current, False)
          }
          False -> {
            use _ <- result.map(conversation.set_model_title_in(
              db,
              state.info.id,
              name,
            ))
            #(config.Configuration(..current, automatic_name: name), True)
          }
        }
      })
    })
  }
  case saved {
    Error(error) -> #(state, Error(error))
    Ok(#(current, changed)) -> {
      let display = config.display_name(current)
      let reply =
        json.object([
          #("name", json.string(display)),
          #("source", json.string("model")),
          #("message", json.string("session named \"" <> display <> "\"")),
        ])
      case changed {
        False -> #(state, Ok(reply))
        True -> {
          let state =
            session_state.State(
              ..state,
              info: conversation.Info(..state.info, title: display),
            )
          let base = "/sessions/" <> state.info.id
          bus.invalidate(["/sessions", base], [state.info.id], False)
          #(session_state.invalidate(state, "session", base), Ok(reply))
        }
      }
    }
  }
}

fn valid(raw: String) -> Result(String, String) {
  case config.clean_name(raw) {
    None -> Error("a name needs some words")
    Some(name) ->
      case text_scalars.length(name) > longest {
        True ->
          Error(
            "keep the name under "
            <> int.to_string(longest)
            <> " characters: it is a title, not a summary",
          )
        False -> Ok(name)
      }
  }
}

fn refuse_owned(current: config.Configuration) -> Result(Nil, String) {
  case
    current.name,
    current.family.member != None || current.family.started_by != None
  {
    Some(name), _ ->
      Error(
        "the user named this session \"" <> name <> "\"; leave their name alone",
      )
    None, True ->
      Error(
        "this session is an agent named by whoever started it; leave its name alone",
      )
    None, False -> Ok(Nil)
  }
}

/// Reserve the first human input once, including when it already has a name.
pub fn claim(
  state: session_state.State(message),
) -> Result(Option(Int), String) {
  store.query(runtime.ledger(state.host), fn(db) {
    store.transaction(db, fn() {
      use claimed <- result.try(store.rows(
        db,
        "UPDATE sessions SET auto_title_attempted=1 WHERE id=? AND auto_title_attempted=0 RETURNING naming_revision",
        [sqlight.text(state.info.id)],
        decode.field(0, decode.int, decode.success),
      ))
      use current <- result.try(config.read_in(db, state.info.id))
      use by_model <- result.try(conversation.title_by_model_in(
        db,
        state.info.id,
      ))
      case
        claimed,
        current.name,
        current.family.member != None || current.family.started_by != None,
        by_model
      {
        [revision], None, False, False -> Ok(Some(revision))
        _, _, _, _ -> Ok(None)
      }
    })
  })
}

pub fn revision(state: session_state.State(message)) -> Result(Int, String) {
  store.query(runtime.ledger(state.host), revision_in(_, state.info.id))
}

fn revision_in(db: sqlight.Connection, id: String) -> Result(Int, String) {
  store.one(
    db,
    "SELECT naming_revision FROM sessions WHERE id=?",
    [sqlight.text(id)],
    decode.field(0, decode.int, decode.success),
    "session not found",
  )
}
