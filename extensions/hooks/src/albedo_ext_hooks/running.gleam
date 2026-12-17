//// One run of a session's own hooks for an event, in the session's kernel.
//// The extension posts a `session_hook` frame and waits for the kernel's
//// verdict on `hooks.answer`, reporting each hook `hooks.started` names and
//// serving each question a PreCompact hook asks through `hooks.ask`
//// meanwhile. A wait is keyed by its session and a fresh nonce, so a kernel
//// answers only its own session's runs, and an answer that arrives after its
//// wait ended finds nothing. The extension's startup spawns one `Waits`
//// process per daemon and hands it to the routes and the hook, so no
//// process-wide name is claimed.
////
//// Only steps the kernel is not running a cell through post a frame: a call
//// a cell makes holds the kernel's loop until it returns, so the kernel runs
//// the hooks on those calls itself (python/bindings/execution/albedo_plugins/hooks_runtime.py).

import albedo_clock
import albedo_process/actor_call
import albedo_sdk/hook
import albedo_sdk/kernel
import albedo_sdk/network_context
import albedo_sdk/rpc
import gleam/bit_array
import gleam/bool
import gleam/crypto
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/result

/// What the kernel tells a waiting run.
pub type Message {
  Answered(hook.Verdict)
  Started(name: String)
  Asked(question: String, reply: Subject(Result(String, String)))
}

/// The hooks to run for one event: `input` is the event as a hooks.json
/// command reads it, as JSON text, and `subject` is what their matchers
/// test. `ask` answers a PreCompact hook's question; other events have none.
/// `running` hears which hook runs and when it asks the model.
pub type Run {
  Run(
    event: String,
    subject: String,
    input: String,
    hooks: List(json.Json),
    wait_ms: Int,
    ask: Option(fn(String) -> Result(String, String)),
    running: fn(hook.Running) -> Nil,
  )
}

/// A run asks at most this many questions, and its wait grows by the time
/// each one takes, up to `ask_ms`.
const max_asks = 4

const ask_ms = 180_000

/// The daemon's runs waiting on their kernels, by session and nonce.
pub opaque type Waits {
  Waits(subject: Subject(Waiting))
}

type Waiting {
  Wait(key: #(String, String), inbox: Subject(Message), reply: Subject(Nil))
  Forget(key: #(String, String))
  Find(key: #(String, String), reply: Subject(Result(Subject(Message), Nil)))
}

/// The daemon's waits, owned by the extension's startup for its lifetime.
/// The process makes its own subject and hands it back, so calls reach its
/// mailbox rather than the caller's.
pub fn start() -> Result(Waits, Nil) {
  let ready = process.new_subject()
  let _pid =
    network_context.spawn_unlinked(fn() {
      let subject = process.new_subject()
      process.send(ready, subject)
      serve(dict.new(), subject)
    })
  process.receive(ready, 5000) |> result.map(Waits)
}

fn serve(
  waiting: Dict(#(String, String), Subject(Message)),
  subject: Subject(Waiting),
) -> Nil {
  case process.receive_forever(subject) {
    Wait(key, inbox, reply) -> {
      process.send(reply, Nil)
      serve(dict.insert(waiting, key, inbox), subject)
    }
    Forget(key) -> serve(dict.delete(waiting, key), subject)
    Find(key, reply) -> {
      process.send(reply, dict.get(waiting, key))
      serve(waiting, subject)
    }
  }
}

/// What the session's hooks answered, or a note saying why they failed open:
/// the kernel could not be reached, or did not answer within the run's wait.
pub fn run(
  waits: Waits,
  events: kernel.Events,
  session: String,
  run: Run,
) -> hook.Verdict {
  let nonce = crypto.strong_random_bytes(16) |> bit_array.base16_encode
  let key = #(session, nonce)
  let inbox = process.new_subject()
  let asks = case run.ask {
    Some(_) -> max_asks
    None -> 0
  }
  // The kernel bounds the hooks at the longest this run could wait.
  let bound = run.wait_ms + asks * ask_ms
  let payload =
    json.object([
      #("nonce", json.string(nonce)),
      #("event", json.string(run.event)),
      #("subject", json.string(run.subject)),
      #("input", json.string(run.input)),
      #("hooks", json.preprocessed_array(run.hooks)),
      #("bound_ms", json.int(bound)),
      #("deadline_ms", json.int(albedo_clock.system_ms() + bound)),
    ])
  // The wait is in place before the kernel can answer it.
  use <- bool.guard(
    actor_call.try_call(waits.subject, 5000, Wait(key, inbox, _)) != Ok(Nil),
    failed("the daemon's hook waits did not answer"),
  )
  let verdict = case events.post(session, "session_hook", payload) {
    Error(why) -> failed("the session's kernel could not be reached: " <> why)
    Ok(Nil) ->
      wait(inbox, run, albedo_clock.monotonic_ms() + run.wait_ms, asks, None)
  }
  process.send(waits.subject, Forget(key))
  drain(inbox)
  verdict
}

fn wait(
  inbox: Subject(Message),
  run: Run,
  deadline: Int,
  asks: Int,
  current: Option(String),
) -> hook.Verdict {
  let left = int.max(deadline - albedo_clock.monotonic_ms(), 0)
  case process.receive(inbox, left) {
    Error(Nil) ->
      failed(
        "the session's kernel did not answer within "
        <> int.to_string(run.wait_ms / 1000)
        <> " s",
      )
    Ok(Answered(verdict)) -> verdict
    Ok(Started(name)) -> {
      run.running(hook.Started(name))
      wait(inbox, run, deadline, asks, Some(name))
    }
    Ok(Asked(question, reply)) -> {
      let started = albedo_clock.monotonic_ms()
      process.send(reply, case run.ask, asks > 0 {
        None, _ -> Error("only PreCompact hooks can ask the model")
        Some(_), False ->
          Error(
            "a hook run asks at most "
            <> int.to_string(max_asks)
            <> " questions",
          )
        Some(ask), True -> asking(run, current, fn() { ask(question) })
      })
      let spent = albedo_clock.monotonic_ms() - started
      wait(inbox, run, deadline + spent, asks - 1, current)
    }
  }
}

/// `ask`, with the hook `current` names shown asking the model meanwhile.
fn asking(
  run: Run,
  current: Option(String),
  ask: fn() -> Result(String, String),
) -> Result(String, String) {
  case current {
    None -> ask()
    Some(name) -> {
      run.running(hook.Asking(name))
      let reply = ask()
      run.running(hook.Started(name))
      reply
    }
  }
}

/// Answers each question still queued once the run is over.
fn drain(inbox: Subject(Message)) -> Nil {
  case process.receive(inbox, 0) {
    Error(Nil) -> Nil
    Ok(Asked(_, reply)) -> {
      process.send(reply, Error("the hook run is over"))
      drain(inbox)
    }
    Ok(Answered(_)) | Ok(Started(_)) -> drain(inbox)
  }
}

/// `hooks.answer`, `hooks.started` and `hooks.ask` from `session`'s kernel.
pub fn handle(
  waits: Waits,
  session: String,
  method: String,
  args: Dynamic,
) -> Result(json.Json, #(String, String)) {
  let invalid = #("invalid", "invalid hooks arguments")
  let over = #("stale", "no hook run is waiting on this nonce")
  case method {
    "hooks.answer" -> {
      use #(nonce, verdict) <- result.try(rpc.args(
        args,
        ["nonce", "verdict"],
        {
          use nonce <- decode.field("nonce", decode.string)
          use verdict <- decode.field("verdict", verdict())
          decode.success(#(nonce, verdict))
        },
        invalid,
      ))
      use inbox <- result.try(find(waits, #(session, nonce), over))
      process.send(inbox, Answered(verdict))
      Ok(json.null())
    }
    "hooks.started" -> {
      use #(nonce, name) <- result.try(rpc.args(
        args,
        ["nonce", "name"],
        {
          use nonce <- decode.field("nonce", decode.string)
          use name <- decode.field("name", decode.string)
          decode.success(#(nonce, name))
        },
        invalid,
      ))
      use inbox <- result.try(find(waits, #(session, nonce), over))
      process.send(inbox, Started(name))
      Ok(json.null())
    }
    "hooks.ask" -> {
      use #(nonce, question) <- result.try(rpc.args(
        args,
        ["nonce", "question"],
        {
          use nonce <- decode.field("nonce", decode.string)
          use question <- decode.field("question", decode.string)
          decode.success(#(nonce, question))
        },
        invalid,
      ))
      use inbox <- result.try(find(waits, #(session, nonce), over))
      case actor_call.try_call(inbox, ask_ms, Asked(question, _)) {
        Ok(Ok(reply)) -> Ok(json.string(reply))
        Ok(Error(why)) -> Error(#("refused", why))
        Error(_) -> Error(over)
      }
    }
    _ -> Error(#("unknown_method", "Unknown hooks method: " <> method))
  }
}

fn find(
  waits: Waits,
  key: #(String, String),
  over: #(String, String),
) -> Result(Subject(Message), #(String, String)) {
  case actor_call.try_call(waits.subject, 2000, Find(key, _)) {
    Ok(Ok(inbox)) -> Ok(inbox)
    _ -> Error(over)
  }
}

/// A verdict as the command helper and the kernel both answer it.
pub fn verdict() -> decode.Decoder(hook.Verdict) {
  let text = decode.optional(decode.string)
  let texts = decode.list(decode.string)
  use block <- decode.optional_field("block", None, text)
  use arguments <- decode.optional_field("arguments", None, text)
  use context <- decode.optional_field("context", [], texts)
  use notes <- decode.optional_field("notes", [], texts)
  use halt <- decode.optional_field("halt", None, text)
  decode.success(hook.Verdict(block, arguments, context, notes, halt))
}

fn failed(reason: String) -> hook.Verdict {
  hook.Verdict(..hook.proceed, notes: ["session hooks failed open: " <> reason])
}
