//// The wait a run of a session's own hooks keeps on its kernel. The kernel
//// side is test/harness/session_hooks_test.py, and the assembled path the
//// e2e suite; here a fake kernel answers through the same route, so what is
//// pinned is the rendezvous: the verdict reaches the run that posted it, a
//// PreCompact question is put to the run's `ask` and answered, with the hook
//// running shown asking meanwhile, another session cannot answer, and every
//// failure fails open with a note.

import albedo_ext_hooks/running
import albedo_sdk/hook
import albedo_sdk/kernel
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string

/// Events whose kernel `answer`s each posted frame, from `session`, given
/// the frame's nonce.
fn kernel(answer: fn(String) -> Nil) -> kernel.Events {
  kernel.Events(post: fn(_session, name, payload) {
    assert name == "session_hook"
    let assert Ok(nonce) =
      json.parse(
        json.to_string(payload),
        decode.field("nonce", decode.string, decode.success),
      )
    process.spawn(fn() { answer(nonce) })
    Ok(Nil)
  })
}

fn args(members: List(#(String, json.Json))) -> Dynamic {
  let assert Ok(args) =
    json.parse(json.to_string(json.object(members)), decode.dynamic)
  args
}

fn run(
  waits: running.Waits,
  events: kernel.Events,
  ask: option.Option(fn(String) -> Result(String, String)),
) -> hook.Verdict {
  running.run(
    waits,
    events,
    "session",
    running.Run("PreCompact", "manual", "{}", [], 500, ask, fn(_) { Nil }),
  )
}

fn answer(
  waits: running.Waits,
  session: String,
  nonce: String,
  context: String,
) -> Nil {
  let verdict = json.object([#("context", json.array([context], json.string))])
  let _ =
    running.handle(
      waits,
      session,
      "hooks.answer",
      args([#("nonce", json.string(nonce)), #("verdict", verdict)]),
    )
  Nil
}

fn question(waits: running.Waits, session: String, nonce: String) -> String {
  case
    running.handle(
      waits,
      session,
      "hooks.ask",
      args([#("nonce", json.string(nonce)), #("question", json.string("why?"))]),
    )
  {
    Ok(reply) -> json.to_string(reply)
    Error(#(code, why)) -> code <> ": " <> why
  }
}

pub fn the_kernel_answers_the_run_that_asked_test() -> Nil {
  let assert Ok(waits) = running.start()
  let asked = process.new_subject()
  let events =
    kernel(fn(nonce) {
      answer(waits, "session", nonce, question(waits, "session", nonce))
    })
  let verdict =
    run(
      waits,
      events,
      Some(fn(question) {
        process.send(asked, question)
        Ok("KEEP")
      }),
    )
  assert verdict.context == ["\"KEEP\""]
  assert process.receive(asked, 0) == Ok("why?")
}

fn started(
  waits: running.Waits,
  session: String,
  nonce: String,
  name: String,
) -> Nil {
  let _ =
    running.handle(
      waits,
      session,
      "hooks.started",
      args([#("nonce", json.string(nonce)), #("name", json.string(name))]),
    )
  Nil
}

pub fn a_run_shows_each_hook_and_its_question_test() -> Nil {
  let assert Ok(waits) = running.start()
  let shown = process.new_subject()
  let events =
    kernel(fn(nonce) {
      started(waits, "session", nonce, "first")
      started(waits, "session", nonce, "keep-tasks")
      answer(waits, "session", nonce, question(waits, "session", nonce))
    })
  let verdict =
    running.run(
      waits,
      events,
      "session",
      running.Run(
        "PreCompact",
        "manual",
        "{}",
        [],
        500,
        Some(fn(_) {
          process.send(shown, hook.Asking("replying"))
          Ok("KEEP")
        }),
        process.send(shown, _),
      ),
    )
  assert verdict.context == ["\"KEEP\""]
  assert drain(shown, [])
    == [
      hook.Started("first"),
      hook.Started("keep-tasks"),
      hook.Asking("keep-tasks"),
      hook.Asking("replying"),
      hook.Started("keep-tasks"),
    ]
}

fn drain(
  shown: process.Subject(hook.Running),
  seen: List(hook.Running),
) -> List(hook.Running) {
  case process.receive(shown, 0) {
    Ok(running) -> drain(shown, [running, ..seen])
    Error(Nil) -> list.reverse(seen)
  }
}

pub fn a_run_without_ask_refuses_a_question_test() -> Nil {
  let assert Ok(waits) = running.start()
  let events =
    kernel(fn(nonce) {
      answer(waits, "session", nonce, question(waits, "session", nonce))
    })
  let verdict = run(waits, events, None)
  assert verdict.context == ["refused: only PreCompact hooks can ask the model"]
}

pub fn another_sessions_kernel_cannot_answer_test() -> Nil {
  let assert Ok(waits) = running.start()
  let forged = process.new_subject()
  let events =
    kernel(fn(nonce) {
      process.send(forged, question(waits, "other", nonce))
      answer(waits, "other", nonce, "FORGED")
    })
  let verdict = run(waits, events, None)
  assert verdict.context == []
  let assert Ok(refused) = process.receive(forged, 0)
  assert string.starts_with(refused, "stale")
  assert verdict.notes
    == [
      "session hooks failed open: the session's kernel did not answer within 0 s",
    ]
}

pub fn an_unreachable_kernel_fails_open_test() -> Nil {
  let assert Ok(waits) = running.start()
  let verdict = run(waits, kernel.no_events(), Some(fn(_) { Error("unused") }))
  assert verdict.notes
    == [
      "session hooks failed open: the session's kernel could not be reached: this host posts no kernel events",
    ]
}

pub fn an_answer_after_the_wait_is_stale_test() -> Nil {
  let assert Ok(waits) = running.start()
  let late = process.new_subject()
  let events =
    kernel(fn(nonce) {
      // nolint: albedo_test_sleep -- Simulated delayed hook event to verify late-question handling.
      process.sleep(700)
      process.send(late, question(waits, "session", nonce))
    })
  let verdict = run(waits, events, Some(fn(_) { Ok("unused") }))
  assert option.is_none(verdict.block)
  assert process.receive(late, 2000)
    == Ok("stale: no hook run is waiting on this nonce")
}
