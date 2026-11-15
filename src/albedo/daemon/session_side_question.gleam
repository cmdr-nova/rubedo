//// Read-only capture and one metered inference attempt, outside the parent run.

import albedo/daemon/conversation
import albedo/daemon/requests
import albedo/daemon/session_history
import albedo/daemon/session_run
import albedo/daemon/shell_commands
import albedo/daemon/turn
import albedo/daemon/usage
import albedo/harness/loop
import albedo/harness/runtime
import albedo/harness/sdk/history
import albedo/harness/sdk/ids
import albedo/harness/sdk/note
import albedo/harness/sdk/profiles as configuration
import albedo/harness/sdk/storage
import albedo/harness/sdk/transcript
import albedo/openai_api/types
import gleam/erlang/process
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/string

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
  use profile <- result.try(case info.provider {
    "" -> configuration.legacy(home)
    name -> configuration.named(home, name)
  })
  use upstream <- result.try(runtime.upstream(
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
  ))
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
