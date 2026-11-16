//// Read-only capture and one metered inference attempt, outside the parent run.

import albedo/daemon/conversation
import albedo/daemon/requests
import albedo/daemon/session_history
import albedo/daemon/session_run
import albedo/daemon/shell_commands
import albedo/daemon/side_question
import albedo/daemon/turn
import albedo/daemon/usage
import albedo/harness/loop
import albedo/harness/runtime
import albedo/harness/sdk/history
import albedo/harness/sdk/ids
import albedo/harness/sdk/note
import albedo/harness/sdk/profiles as configuration
import albedo/harness/sdk/storage
import albedo/harness/sdk/store
import albedo/harness/sdk/transcript
import albedo/openai_api/types
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

/// Whether `session` has a persisted side question row.
pub fn has(ledger: store.Store, session: String) -> Result(Bool, String) {
  store.read(
    ledger,
    "SELECT 1 FROM session_side_questions WHERE session=?",
    [sqlight.text(session)],
    decode.dynamic,
  )
  |> result.map(fn(rows) { rows != [] })
}

/// Persists `exchange` for `session` so a restart preserves its state.
pub fn save(
  ledger: store.Store,
  session: String,
  exchange: side_question.Exchange,
) -> Result(Nil, String) {
  let #(status, answer, checkpoint, failure, cont_status, cont_session) = case
    exchange.progress
  {
    side_question.Running(..) -> #("running", None, None, None, None, None)
    side_question.Cancelled -> #("cancelled", None, None, None, None, None)
    side_question.Failed(reason) -> #(
      "failed",
      None,
      None,
      Some(reason),
      None,
      None,
    )
    side_question.Answered(text, cp, continuation) -> {
      let #(cs, cid) = case continuation {
        side_question.NotContinued -> #("none", None)
        side_question.Continuing(target) -> #("continuing", Some(target))
        side_question.Continued(target) -> #("continued", Some(target))
      }
      #("answered", Some(text), Some(cp), None, Some(cs), cid)
    }
  }
  store.write(
    ledger,
    "INSERT INTO session_side_questions(session,id,question,asked_at,dismissed,status,answer,checkpoint,failure,continuation_status,continuation_session) VALUES(?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(session) DO UPDATE SET id=excluded.id,question=excluded.question,asked_at=excluded.asked_at,dismissed=excluded.dismissed,status=excluded.status,answer=excluded.answer,checkpoint=excluded.checkpoint,failure=excluded.failure,continuation_status=excluded.continuation_status,continuation_session=excluded.continuation_session",
    [
      sqlight.text(session),
      sqlight.text(exchange.id),
      sqlight.text(exchange.question),
      sqlight.int(exchange.asked_at),
      sqlight.int(case exchange.dismissed {
        True -> 1
        False -> 0
      }),
      sqlight.text(status),
      sqlight.nullable(sqlight.text, answer),
      sqlight.nullable(sqlight.int, checkpoint),
      sqlight.nullable(sqlight.text, failure),
      sqlight.nullable(sqlight.text, cont_status),
      sqlight.nullable(sqlight.text, cont_session),
    ],
  )
}

/// Loads the latest side question for `session`; marks an interrupted `running`
/// row failed and clears continuations whose target session no longer exists.
pub fn load(
  ledger: store.Store,
  session: String,
) -> Result(Option(side_question.Exchange), String) {
  use rows <- result.try(
    store.read(
      ledger,
      "SELECT q.id,q.question,q.asked_at,q.dismissed,q.status,q.answer,q.checkpoint,q.failure,q.continuation_status,q.continuation_session,EXISTS(SELECT 1 FROM sessions s WHERE s.id=q.continuation_session) FROM session_side_questions q WHERE q.session=?",
      [sqlight.text(session)],
      {
        use id <- decode.field(0, decode.string)
        use question <- decode.field(1, decode.string)
        use asked_at <- decode.field(2, decode.int)
        use dismissed <- decode.field(3, sqlight.decode_bool())
        use status <- decode.field(4, decode.string)
        use answer <- decode.field(5, decode.optional(decode.string))
        use checkpoint <- decode.field(6, decode.optional(decode.int))
        use failure <- decode.field(7, decode.optional(decode.string))
        use cont_status <- decode.field(8, decode.optional(decode.string))
        use cont_session <- decode.field(9, decode.optional(decode.string))
        use cont_exists <- decode.field(10, sqlight.decode_bool())
        decode.success(#(
          id,
          question,
          asked_at,
          dismissed,
          status,
          answer,
          checkpoint,
          failure,
          cont_status,
          cont_session,
          cont_exists,
        ))
      },
    ),
  )
  case list.first(rows) {
    Error(Nil) -> Ok(None)
    Ok(#(
      id,
      question,
      asked_at,
      dismissed,
      status,
      answer,
      checkpoint,
      failure,
      cont_status,
      cont_session,
      cont_exists,
    )) -> {
      let #(progress, repair) = case status, answer, checkpoint {
        "running", _, _ -> #(
          side_question.Failed("side question interrupted by daemon restart"),
          True,
        )
        "cancelled", _, _ -> #(side_question.Cancelled, False)
        "failed", _, _ -> #(
          side_question.Failed(option.unwrap(failure, "side question failed")),
          False,
        )
        "answered", Some(text), Some(cp) -> {
          let #(cont, repair) = case cont_status, cont_session, cont_exists {
            Some("continued"), Some(target), True -> #(
              side_question.Continued(target),
              False,
            )
            Some("continued"), _, False -> #(side_question.NotContinued, True)
            Some("continuing"), Some(target), True -> #(
              side_question.Continued(target),
              True,
            )
            Some("continuing"), _, False -> #(side_question.NotContinued, True)
            _, _, _ -> #(side_question.NotContinued, False)
          }
          #(side_question.Answered(text, cp, cont), repair)
        }
        _, _, _ -> #(side_question.Failed("side question unavailable"), True)
      }
      let exchange =
        side_question.Exchange(id, question, asked_at, dismissed, progress)
      case repair {
        True -> {
          let _ = save(ledger, session, exchange)
          Nil
        }
        False -> Nil
      }
      Ok(Some(exchange))
    }
  }
}

pub type Capture {
  Capture(
    host: runtime.Runtime,
    home: String,
    info: conversation.Info,
    prepared: runtime.Prepared,
    pin: loop.Pin,
  )
}

pub type Answer {
  Answer(text: String, checkpoint: Int)
}

pub fn start(
  capture: Capture,
  question: String,
  owner: process.Subject(message),
  finished: fn(session_run.Supervised(Answer)) -> message,
) -> #(process.Pid, turn.Latch) {
  session_run.supervised(
    owner,
    300_000,
    fn(stop) { generate(capture, question, owner, stop) },
    finished,
  )
}

fn generate(
  capture: Capture,
  question: String,
  owner: process.Subject(message),
  stop: turn.Latch,
) -> Result(Answer, String) {
  let Capture(host, home, info, prepared, pin) = capture
  let ledger = runtime.ledger(host)
  use boundary <- result.try(history.snapshot(storage.host(ledger), info.id))
  use _ <- result.try(case boundary.upper {
    0 -> Error("there is no conversation to ask about yet")
    _ -> Ok(Nil)
  })
  use inputs <- result.try(session_history.entries_through(
    ledger,
    info.id,
    info.provider,
    info.protocol,
    boundary.upper,
  ))
  use profile <- result.try(
    case info.provider {
      "" -> configuration.legacy(home)
      name -> configuration.named(home, name)
    }
    |> result.map_error(configuration.explain),
  )
  use upstream <- result.try(
    runtime.upstream(
      host,
      info.id,
      home,
      profile.name,
      profile.extension,
      info.model,
      info.protocol,
      info.effort,
      info.fast,
      info.cyber_access,
    )
    |> result.map_error(runtime.upstream_error_text),
  )
  let upstream = session_run.stoppable(upstream, owner, stop)
  use #(request, _) <- result.try(loop.rebuild(
    host,
    prepared,
    info.model,
    upstream.resolved_effort,
    pin,
    upstream,
    list.reverse(inputs),
  ))
  let prompt =
    note.wrap(
      "side-question",
      "The user is asking a side question. The main task continues separately and does not wait for this answer. Answer in one reply from what this conversation already contains. Do not call tools: none will run, so nothing can be read, executed or looked up for this answer. If the conversation does not contain the answer, say so. Do not continue the main task.",
    )
    <> "\n\n"
    <> question
  let request =
    types.Request(
      ..request,
      input: list.append(request.input, [
        transcript.stamp(types.User(prompt), option.Some(usage.now())),
      ]),
      options: types.Options(..request.options, patient: False),
    )
  let prefix =
    requests.direct_prefix(
      option.unwrap(request.instructions, ""),
      request.tools,
      request.input,
    )
  use reply <- result.try(loop.side(
    loop.CallContext(
      ledger,
      upstream,
      info.id,
      profile.name,
      ids.random_hex(16),
      None,
    ),
    request,
    prefix,
  ))
  use text <- result.try(case string.trim(reply.text), reply.finish {
    "", types.ToolCalls ->
      Error("the model asked for a tool; a side question cannot run tools")
    "", _ -> Error("the model returned no answer")
    _, types.LengthLimit ->
      Ok(reply.text <> "\n\n[Answer cut at the model output limit.]")
    _, _ -> Ok(reply.text)
  })
  let text = case string.byte_size(text) > 65_536 {
    True ->
      shell_commands.prefix(text, 65_480)
      <> "\n\n[Answer cut at the side question limit.]"
    False -> text
  }
  Ok(Answer(text, boundary.upper))
}
