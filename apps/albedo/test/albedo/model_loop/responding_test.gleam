//// Defects: the loop announcing that a turn's model responds before any
//// output (at the request's start, on an empty delta, or for a request a
//// restart cut off before it answered, or one that failed first), more than
//// once for one request, not at all for tool call arguments or for a
//// provider that answers whole, or not right after the first output.

import albedo/context/provider_request
import albedo/kernel/result_view
import albedo/model_loop/loop
import albedo/model_loop/repetition
import albedo/observation/events as view
import albedo/runtime
import albedo/session/session_fixture
import albedo/session/session_policy
import albedo/session/turn
import albedo_env
import albedo_model as types
import albedo_protect
import albedo_sdk/extension
import albedo_sdk/hook
import albedo_sdk/transcript
import gleam/dynamic
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{type Option, None, Some}

/// One provider request: whether a new message restarts it before it
/// streams, what it streams, and how it ends.
type Request {
  Request(
    restart: Bool,
    events: List(types.Event),
    result: Result(types.Turn, types.Error),
  )
}

pub fn thinking_announces_once_right_after_its_first_output_test() -> Nil {
  let assert #(Ok(_), log) =
    run([
      Request(
        False,
        [
          types.Started("r1"),
          types.ThinkingDelta(""),
          types.ThinkingDelta("hm"),
          types.TextDelta(0, 0, "hi"),
          types.TextDelta(0, 0, " there"),
        ],
        Ok(text_turn("hi there")),
      ),
    ])
  assert log == ["thinking:hm", "responding", "text:hi", "text: there"]
}

pub fn a_whole_answer_announces_once_test() -> Nil {
  let assert #(Ok(_), log) = run([Request(False, [], Ok(text_turn("done")))])
  assert log == ["responding"]
}

pub fn each_request_that_answers_announces_test() -> Nil {
  let assert #(Ok(_), log) =
    run([
      Request(
        False,
        [
          types.CallStarted(0, "c1", "python"),
          types.ArgumentsDelta(0, "python", ""),
          types.ArgumentsDelta(0, "python", "{}"),
        ],
        Ok(tool_turn("c1")),
      ),
      Request(False, [types.TextDelta(0, 0, "ok")], Ok(text_turn("ok"))),
    ])
  assert log == ["responding", "text:ok", "responding"]
}

pub fn a_request_restarted_before_it_answers_announces_nothing_test() -> Nil {
  let assert #(Ok(_), log) =
    run([
      Request(True, [types.TextDelta(0, 0, "late")], Ok(text_turn("late"))),
      Request(False, [types.TextDelta(0, 0, "fresh")], Ok(text_turn("fresh"))),
    ])
  assert log == ["text:fresh", "responding"]
}

pub fn a_request_that_fails_before_it_answers_announces_nothing_test() -> Nil {
  let assert #(Error(_), log) =
    run([Request(False, [types.Started("r1")], Error(types.Cancelled))])
  assert log == []
}

pub fn a_tool_free_request_refuses_an_unsolicited_call_test() -> Nil {
  let name = "RUBEDO_MODEL_TOOLS_OFF"
  let previous = albedo_env.lookup(name)
  use <- albedo_protect.finally(after: fn() {
    case previous {
      None -> albedo_env.unset(name)
      Some(value) -> albedo_env.set(name, value)
    }
  })
  albedo_env.set(name, "")
  assert session_policy.model_tools_off("fixture", "model")
  assert session_policy.model_tools_off("second-provider", "different-model")
  let assert #(Error(reason), log) =
    run([
      Request(False, [], Ok(tool_turn("forbidden"))),
      Request(
        False,
        [types.TextDelta(0, 0, "unexpected")],
        Ok(text_turn("unexpected")),
      ),
    ])
  assert reason == "provider attempted a tool call in a tool-free request"
  assert log == ["responding"]
  let assert #(Ok(_), log) = run([Request(False, [], Ok(text_turn("safe")))])
  assert log == ["responding"]
}

fn run(
  script: List(Request),
) -> #(Result(Option(String), String), List(String)) {
  let stop = turn.latch()
  let self = process.self()
  let run =
    turn.new_run("run-1", self, process.monitor(self), stop, turn.Turn(None))
  let requests = process.new_subject()
  list.each(script, process.send(requests, _))
  let published = process.new_subject()
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [blocker()])
  session_fixture.initialise(host)
  session_fixture.create(host, "s", "/tmp")
  let assert Ok(prepared) = runtime.prepare_session(host, "s", "/tmp")
  let state =
    fixture_loop(host, prepared, upstream(requests, run), published, stop)
  let initial = [
    transcript.Entry(types.User("start"), Some(1), None, None, None, None, True),
  ]
  let result =
    loop.run(state, "run-1", initial, 0)
    |> option_text
  runtime.stop(host)
  #(result, drain(published, []))
}

fn option_text(
  result: Result(Option(String), loop.Failure),
) -> Result(Option(String), String) {
  case result {
    Ok(text) -> Ok(text)
    Error(failure) -> Error(loop.failure_message(failure))
  }
}

fn drain(subject: Subject(String), log: List(String)) -> List(String) {
  case process.receive(subject, 0) {
    Ok(entry) -> drain(subject, [entry, ..log])
    Error(Nil) -> list.reverse(log)
  }
}

fn upstream(requests: Subject(Request), run: turn.Run) -> extension.Upstream {
  extension.Upstream(
    endpoint: "fixture",
    protocol: types.Responses,
    stream: fn(_, on_event) {
      let assert Ok(request) = process.receive(requests, 100)
      case request.restart {
        True -> turn.restart_request(run)
        False -> Nil
      }
      list.each(request.events, fn(event) {
        let _control = on_event(event)
        Nil
      })
      request.result
    },
    explain: fn(_) { None },
    account: fn() { None },
    cache_marks: fn(_) { [] },
    images: types.any_images,
    output: extension.NoCeiling,
    resolved_effort: None,
    model_info: None,
    count: None,
    files: None,
  )
}

fn record(published: Subject(String), event: view.Event) -> Bool {
  case event {
    view.Responding -> process.send(published, "responding")
    view.Text(text:, ..) if text != "" ->
      process.send(published, "text:" <> text)
    view.Thinking(text:, ..) if text != "" ->
      process.send(published, "thinking:" <> text)
    _ -> Nil
  }
  True
}

/// Blocks every tool call, so a turn goes on to its next request without a
/// kernel.
fn blocker() -> extension.Extension {
  extension.Extension(
    "responding-fixture",
    "blocks every tool call",
    [],
    [
      extension.hook_plugin(fn(_, event) {
        case event {
          hook.Calling(_) ->
            hook.Verdict(..hook.proceed, block: Some("blocked"))
          _ -> hook.proceed
        }
      }),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn tool_turn(call_id: String) -> types.Turn {
  let item =
    types.replay_item(
      types.Responses,
      dynamic.properties([
        #(dynamic.string("type"), dynamic.string("function_call")),
        #(dynamic.string("id"), dynamic.string("fc_" <> call_id)),
        #(dynamic.string("call_id"), dynamic.string(call_id)),
        #(dynamic.string("name"), dynamic.string("python")),
        #(dynamic.string("arguments"), dynamic.string("{}")),
      ]),
    )
  types.Turn(
    response_id: None,
    output: [item],
    tool_calls: [types.ToolCall(call_id, "python", "{}")],
    usage: None,
    finish: types.ToolCalls,
    thought_ms: None,
    call_indices: [#(call_id, 0)],
    thread: None,
  )
}

fn text_turn(body: String) -> types.Turn {
  let item =
    types.replay_item(
      types.ChatCompletions,
      dynamic.properties([
        #(dynamic.string("role"), dynamic.string("assistant")),
        #(dynamic.string("content"), dynamic.string(body)),
      ]),
    )
  types.Turn(
    response_id: None,
    output: [item],
    tool_calls: [],
    usage: None,
    finish: types.Complete,
    thought_ms: None,
    call_indices: [],
    thread: None,
  )
}

fn fixture_loop(
  host: runtime.Runtime,
  prepared: runtime.Prepared,
  upstream: extension.Upstream,
  published: Subject(String),
  stop: turn.Latch,
) -> loop.Loop {
  loop.Loop(
    "model",
    None,
    host,
    prepared,
    fn() { Error("unused") },
    provider_request.Unpinned,
    upstream,
    record(published, _),
    "gen-1",
    accept_progress,
    accept_progress,
    ignore,
    ignore,
    fn(_, _, _, _, _) { Ok(#(1, Some(1))) },
    fn(_, _, _, _, _, _) { Nil },
    fn() { Ok(#(2, [])) },
    ignore,
    ignore,
    "s",
    "provider",
    "run-1",
    None,
    ignore,
    False,
    0,
    fn(_) { Ok(#(1, [])) },
    0,
    0,
    fn() { Ok(loop.Unchanged) },
    fn() { turn.quieted(stop) },
    fn() { turn.quieted(stop) },
    fn() { turn.unquiet(stop) },
    repetition.new(),
    False,
    False,
    Some(stop),
    Some("start"),
    result_view.fresh(),
    None,
  )
}

fn accept_progress(_: Int, _: Int, _: Int, _: String, _: String) -> Bool {
  True
}

fn ignore(_: a) -> Nil {
  Nil
}
