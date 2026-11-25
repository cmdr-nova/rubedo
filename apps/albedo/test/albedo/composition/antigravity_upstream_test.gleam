//// Antigravity's upstream as a session sees it, over a scripted send in place
//// of the network: account selection, the request counter, the encoder, the
//// signature fallback, and the real stream reducer. The defects: a request
//// sent to another route or with another identity, a counter index reused
//// or reset, the request identity changing between turns of one session, a
//// signed tool call not replayed with its signature, a refused cross-effort
//// replay not resent portably (or resent when it must not be, or more than
//// once), and a title request spending the session's counter.
////
//// These replace the end-to-end scenarios that needed a sealed daemon build
//// whose HTTP client was rewritten to reach a loopback fake.

import albedo/runtime
import albedo_ext_antigravity/counter
import albedo_ext_antigravity/extension as antigravity
import albedo_ext_antigravity/generated/sql/counter_sql
import albedo_model as types
import albedo_model_stream.{type Reducer}
import albedo_openai
import albedo_sdk/extension
import albedo_sdk/key_environment
import albedo_sdk/storage
import albedo_sqlite
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/string_tree
import sqlight

const inference =
  "https://daily-cloudcode-pa.googleapis.com/v1internal:streamGenerateContent?alt=sse"

const token = "fixture-antigravity"

const signature = "Zml4dHVyZS1zaWduYXR1cmU="

const gemini = "gemini-3-flash"

const claude = "claude-opus-5-5"

/// What one scripted exchange answers: the response's SSE data payloads, or
/// a failure status and body.
type Answer {
  Frames(List(String))
  Failure(Int, String)
}

type Sent {
  Sent(url: String, headers: List(#(String, String)), body: Dynamic)
}

type Fixture {
  Fixture(
    home: String,
    host: runtime.Runtime,
    scope: storage.Storage,
    sent: process.Subject(Sent),
    answers: process.Subject(Answer),
  )
}

pub fn a_tool_turn_replays_its_signed_call_with_one_session_identity_test() -> Nil {
  use fixture <- with_fixture
  let session = upstream(fixture, "session-a", gemini, None)
  answer(fixture, Frames([signed_call("multiply first")]))
  let assert Ok(first) = session.stream(request([types.User("calculate")]), go)
  let assert [call] = first.tool_calls
  answer(fixture, Frames([text_reply("the answer is 42")]))
  let assert Ok(_) =
    session.stream(
      request([
        types.User("calculate"),
        types.Replay(only(first.output)),
        types.ToolOutput(call.id, "42", []),
      ]),
      go,
    )
  let assert [one, two] = drain(fixture.sent, [])
  assert one.url == inference
  assert header(one, "authorization") == Ok("Bearer " <> token)
  assert header(one, "user-agent")
    == Ok(
      "antigravity/hub/2.32.1 (aidev_client; os_type=darwin; arch=arm64; cl=1021296516)",
    )
  assert text_at(one.body, ["project"]) == "fixture-project"
  assert text_at(one.body, ["model"]) == gemini
  assert text_at(one.body, ["requestType"]) == "agent"
  let first_identity = identity(one, 1, 0)
  assert identity(two, 2, 1) == first_identity
  assert list.contains(tool_names(one.body), "python")
  // The call goes back with Google's signature, and its result follows it.
  let replayed = parts(two.body)
  let assert Ok(call_part) =
    list.find(replayed, fn(part) { has(part, ["functionCall"]) })
  assert text_at(call_part, ["thoughtSignature"]) == signature
  assert list.any(replayed, fn(part) {
    has(part, ["functionResponse"]) && string.contains(json_text(part), "42")
  })
  // Another session has its own identity and counter.
  let other = upstream(fixture, "session-b", gemini, None)
  answer(fixture, Frames([text_reply("hi")]))
  let assert Ok(_) = other.stream(request([types.User("hello")]), go)
  let assert [three] = drain(fixture.sent, [])
  let #(cascade, trajectory, number) = identity(three, 1, 0)
  assert cascade != first_identity.0
  assert trajectory != first_identity.1
  assert number != first_identity.2
}

pub fn a_title_request_spends_no_counter_index_test() -> Nil {
  use fixture <- with_fixture
  let session = upstream(fixture, "session-a", gemini, None)
  answer(fixture, Frames([text_reply("Arithmetic")]))
  let title =
    types.Request(
      ..request([types.User("{\"task\":\"session_title\"}")]),
      tools: [],
      options: types.Options(..types.defaults, purpose: types.SessionTitle),
    )
  let assert Ok(_) = session.stream(title, go)
  answer(fixture, Frames([text_reply("hi")]))
  let assert Ok(_) = session.stream(request([types.User("calculate")]), go)
  let assert [checkpoint, turn] = drain(fixture.sent, [])
  assert text_at(checkpoint.body, ["requestType"]) == "checkpoint"
  let assert ["checkpoint", _] =
    string.split(text_at(checkpoint.body, ["requestId"]), "/")
  assert !has(checkpoint.body, ["request", "tools"])
  assert !has(checkpoint.body, ["request", "labels"])
  let _ = identity(turn, 1, 0)
  Nil
}

/// Earlier turns of another effort replay their signatures; a refusal of
/// those resends the request once, portably, with the same request id.
pub fn a_refused_cross_effort_replay_is_resent_once_portably_test() -> Nil {
  use fixture <- with_fixture
  let history = signed_history(fixture, "session-a")
  answer(fixture, Failure(400, signature_refused()))
  answer(fixture, Frames([text_reply("portable retry accepted")]))
  let assert Ok(_) =
    upstream(fixture, "session-a", claude, Some(types.Low)).stream(
      high(request(history)),
      go,
    )
  let assert [first, retry] = drain(fixture.sent, [])
  assert text_at(first.body, ["model"]) == claude <> "-high"
  assert text_at(retry.body, ["model"]) == claude <> "-high"
  assert list.any(parts(first.body), fn(part) {
    text_at(part, ["thoughtSignature"]) == signature
  })
  assert !list.any(parts(retry.body), fn(part) {
    has(part, ["thoughtSignature"])
  })
  assert list.any(parts(retry.body), fn(part) { has(part, ["functionCall"]) })
  assert list.any(parts(retry.body), fn(part) {
    has(part, ["functionResponse"])
  })
  assert header(retry, "authorization") == header(first, "authorization")
  assert text_at(retry.body, ["requestId"])
    == text_at(first.body, ["requestId"])
  assert identity(first, 3, 2) == identity(retry, 3, 3)
}

pub fn a_refusal_is_resent_only_for_a_cross_effort_replay_and_only_once_test() -> Nil {
  use fixture <- with_fixture
  // The same variant replays exactly what it signed: nothing to fall back to.
  let history = signed_history(fixture, "same")
  answer(fixture, Failure(400, signature_refused()))
  let assert Error(types.Refused(types.ReplayRejected, ..)) =
    upstream(fixture, "same", claude, Some(types.Low)).stream(
      request(history),
      go,
    )
  assert list.length(drain(fixture.sent, [])) == 1
  // A refusal that is not about the replay is not resent.
  let history = signed_history(fixture, "unrelated")
  answer(fixture, Failure(400, refused("invalid request")))
  let assert Error(_) =
    upstream(fixture, "unrelated", claude, Some(types.Low)).stream(
      high(request(history)),
      go,
    )
  assert list.length(drain(fixture.sent, [])) == 1
  // The portable resend is the last attempt.
  let history = signed_history(fixture, "twice")
  answer(fixture, Failure(400, signature_refused()))
  answer(fixture, Failure(400, signature_refused()))
  let assert Error(types.Refused(types.ReplayRejected, ..)) =
    upstream(fixture, "twice", claude, Some(types.Low)).stream(
      high(request(history)),
      go,
    )
  assert list.length(drain(fixture.sent, [])) == 2
}

/// Claude behind Cloud Code Assist takes 30 MB a request, which a session of
/// screenshots passes long before its window. The refusal reads as a request
/// too long, so the loop compacts and resends it, and the same request is
/// not sent again here.
pub fn a_body_over_googles_byte_limit_is_a_request_too_long_test() -> Nil {
  use fixture <- with_fixture
  let message = "The message size (34433569 bytes) exceeds 30.000MB limit."
  answer(
    fixture,
    Failure(
      400,
      json.to_string(
        json.object([
          #(
            "error",
            json.object([
              #("code", json.int(400)),
              #("message", json.string(message)),
              #("status", json.string("FAILED_PRECONDITION")),
            ]),
          ),
        ]),
      ),
    ),
  )
  let session = upstream(fixture, "oversized", claude, Some(types.Low))
  let assert Error(failure) =
    session.stream(request([types.User("one screenshot too many")]), go)
  assert failure == types.Refused(types.ContextTooLong, Some(400), message)
  assert session.explain(failure)
    == Some("Cloud Code Assist API error (400): " <> message)
  assert list.length(drain(fixture.sent, [])) == 1
}

/// Concurrent requests of one session take distinct consecutive indexes; a
/// restart continues the sequence; an exhausted counter refuses before any
/// send and keeps its value; forgetting the session drops its row.
pub fn the_request_counter_never_reuses_or_resets_an_index_test() -> Nil {
  use fixture <- with_fixture
  let done = process.new_subject()
  list.each(list.repeat(Nil, 8), fn(_) {
    process.spawn(fn() {
      process.send(done, counter.reserve(fixture.scope, "shared"))
    })
  })
  let reserved =
    list.map(list.repeat(Nil, 8), fn(_) {
      let assert Ok(Ok(reservation)) = process.receive(done, 10_000)
      reservation
    })
  assert list.sort(list.map(reserved, fn(r) { r.index }), int.compare)
    == [0, 1, 2, 3, 4, 5, 6, 7]
  let assert [first, ..] = reserved
  assert list.all(reserved, fn(r) { r.trajectory == first.trajectory })
  let assert Ok(next) = counter.reserve(fixture.scope, "shared")
  assert next.index == 8
  let maximum = 9_223_372_036_854_775_807
  let assert Ok(_) =
    storage.query(fixture.scope, fn(db) {
      albedo_sqlite.run(
        "UPDATE antigravity_request_state SET next_request=? WHERE session=?",
        on: db,
        with: [sqlight.int(maximum), sqlight.text("shared")],
      )
    })
  let assert Error(_) =
    upstream(fixture, "shared", gemini, None).stream(
      request([types.User("must not send")]),
      go,
    )
  assert drain(fixture.sent, []) == []
  assert next_request(fixture.scope, "shared") == [maximum]
  let assert Ok(_) =
    storage.query(fixture.scope, fn(db) {
      counter_sql.delete_session(db: db, session: "shared")
    })
  assert next_request(fixture.scope, "shared") == []
}

pub fn a_restart_continues_the_request_counter_test() -> Nil {
  let home = scratch()
  let database = home <> "/albedo.sqlite"
  let assert Ok(host) = runtime.start_with_extensions(database, [])
  let scope = counter_scope(host)
  let assert Ok(one) = counter.reserve(scope, "s")
  let assert Ok(two) = counter.reserve(scope, "s")
  runtime.stop(host)
  let assert Ok(host) = runtime.start_with_extensions(database, [])
  let assert Ok(three) = counter.reserve(counter_scope(host), "s")
  runtime.stop(host)
  assert [one.index, two.index, three.index] == [0, 1, 2]
  assert three.trajectory == one.trajectory
  let _ = del_dir_r(home)
  Nil
}

/// A spent quota that names no model is the requested model's meter, and
/// the mark keeps every other field of the saved account.
pub fn a_quota_without_a_model_marks_the_requested_meter_test() -> Nil {
  use fixture <- with_fixture
  answer(
    fixture,
    Failure(
      429,
      limit([
        json.object([
          #("@type", json.string("type.googleapis.com/google.rpc.ErrorInfo")),
          #("reason", json.string("QUOTA_EXHAUSTED")),
        ]),
      ]),
    ),
  )
  let assert Error(_) =
    upstream(fixture, "quota", claude, Some(types.Low)).stream(
      impatient(request([types.User("quota response")])),
      go,
    )
  let _ = drain(fixture.sent, [])
  let account = saved_account(fixture)
  let assert Ok(meters) =
    decode.run(
      account,
      decode.at(["limitedMeters"], decode.dict(decode.string, decode.int)),
    )
  assert dict.keys(meters) == ["claude"]
  assert !has(account, ["limitedUntil"])
  assert has(account, ["extension_metadata", "keep"])
  assert text_at(account, ["access"]) == token
}

/// A model out of capacity for everyone, or a limit whose details cannot be
/// read, is no account's limit: nothing is marked.
pub fn a_limit_not_attributed_to_the_account_marks_nothing_test() -> Nil {
  use fixture <- with_fixture
  list.each(
    [
      limit([
        json.object([#("reason", json.string("MODEL_CAPACITY_EXHAUSTED"))]),
      ]),
      json.to_string(
        json.object([
          #(
            "error",
            json.object([
              #("code", json.int(429)),
              #("status", json.string("RESOURCE_EXHAUSTED")),
              #("details", json.null()),
            ]),
          ),
        ]),
      ),
    ],
    fn(body) {
      answer(fixture, Failure(429, body))
      let assert Error(_) =
        upstream(fixture, "capacity", claude, Some(types.Low)).stream(
          impatient(request([types.User("busy")])),
          go,
        )
      let _ = drain(fixture.sent, [])
      let account = saved_account(fixture)
      assert !has(account, ["limitedMeters"])
      assert !has(account, ["limitedUntil"])
    },
  )
}

/// Google's suspension is recorded on the account with its appeal, and the
/// session cannot reach a model again without another request to Google.
pub fn a_suspended_account_is_recorded_and_never_used_again_test() -> Nil {
  use fixture <- with_fixture
  answer(fixture, Failure(403, suspension()))
  let session = upstream(fixture, "suspended", gemini, None)
  let assert Error(failure) = session.stream(request([types.User("first")]), go)
  let assert Some(explained) = session.explain(failure)
  assert string.contains(explained, "https://forms.gle/hGzM9MEUv2azZsrb9")
  assert list.length(drain(fixture.sent, [])) == 1
  let account = saved_account(fixture)
  assert text_at(account, ["suspended", "reason"]) == "TOS_VIOLATION"
  assert text_at(account, ["suspended", "appealUrl"])
    == "https://forms.gle/hGzM9MEUv2azZsrb9"
  assert has(account, ["extension_metadata", "keep"])
  let context =
    extension.ModelContext(
      fixture.home,
      "suspended",
      "",
      "antigravity",
      gemini,
      types.ChatCompletions,
      None,
      False,
      None,
      key_environment.empty(),
      fixture.scope,
    )
  let assert Some(Error(_)) = antigravity.resolve_with(context, send(fixture))
  assert drain(fixture.sent, []) == []
}

// ---- the scripted send -------------------------------------------------------

fn upstream(
  fixture: Fixture,
  session: String,
  model: String,
  effort: option.Option(types.Effort),
) -> extension.Upstream {
  let context =
    extension.ModelContext(
      fixture.home,
      session,
      "",
      "antigravity",
      model,
      types.ChatCompletions,
      effort,
      False,
      None,
      key_environment.empty(),
      fixture.scope,
    )
  let assert Some(Ok(upstream)) =
    antigravity.resolve_with(context, send(fixture))
  upstream
}

fn send(fixture: Fixture) -> antigravity.Send {
  fn(exchange: albedo_openai.Exchange, reducer: Reducer, on_event) {
    let assert Ok(body) =
      json.parse(string_tree.to_string(exchange.body), decode.dynamic)
    process.send(fixture.sent, Sent(exchange.url, exchange.headers, body))
    let assert Ok(answer) = process.receive(fixture.answers, 0)
      as "an exchange the script did not expect"
    case answer {
      Failure(status, body) -> Error(exchange.refusal(status, body))
      Frames(frames) -> reduce(reducer, frames, on_event)
    }
  }
}

fn reduce(
  reducer: Reducer,
  frames: List(String),
  on_event: fn(types.Event) -> types.Control,
) -> Result(types.Turn, types.Error) {
  case frames {
    [] -> reducer.finish()
    [frame, ..rest] -> {
      use #(next, events, turn) <- result.try(reducer.feed(frame))
      list.each(events, on_event)
      case turn {
        Some(turn) -> Ok(turn)
        None -> reduce(next, rest, on_event)
      }
    }
  }
}

fn answer(fixture: Fixture, answer: Answer) -> Nil {
  process.send(fixture.answers, answer)
}

/// A session's first Claude turn at low effort: a signed tool call, then its
/// result, as the history a later request carries.
fn signed_history(fixture: Fixture, session: String) -> List(types.Input) {
  let low = upstream(fixture, session, claude, Some(types.Low))
  answer(fixture, Frames([signed_call("signed thought")]))
  let assert Ok(turn) = low.stream(request([types.User("calculate")]), go)
  let assert [call] = turn.tool_calls
  answer(fixture, Frames([text_reply("42")]))
  let history = [
    types.User("calculate"),
    types.Replay(only(turn.output)),
    types.ToolOutput(call.id, "42", []),
  ]
  let assert Ok(answered) = low.stream(request(history), go)
  let _ = drain(fixture.sent, [])
  list.append(history, [
    types.Replay(only(answered.output)),
    types.User("use high effort"),
  ])
}

fn signed_call(thought: String) -> String {
  frame(
    "[{\"text\":"
    <> json.to_string(json.string(thought))
    <> ",\"thought\":true},{\"functionCall\":{\"name\":\"python\",\"args\":{\"code\":\"print(6 * 7)\"}},\"thoughtSignature\":\""
    <> signature
    <> "\"}]",
  )
}

fn text_reply(text: String) -> String {
  frame("[{\"text\":" <> json.to_string(json.string(text)) <> "}]")
}

/// One Cloud Code Assist frame: a Gemini chunk in its service envelope.
fn frame(parts: String) -> String {
  "{\"response\":{\"responseId\":\"fixture-response\",\"modelVersion\":\"fixture-served\",\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":"
  <> parts
  <> "},\"finishReason\":\"STOP\"}],\"usageMetadata\":{\"promptTokenCount\":10,\"candidatesTokenCount\":3}},\"traceId\":\"fixture-trace\"}"
}

fn limit(details: List(json.Json)) -> String {
  json.to_string(
    json.object([
      #(
        "error",
        json.object([
          #("code", json.int(429)),
          #("status", json.string("RESOURCE_EXHAUSTED")),
          #("details", json.preprocessed_array(details)),
        ]),
      ),
    ]),
  )
}

/// Google's suspension body as reported in oh-my-pi issue 18341.
fn suspension() -> String {
  "{\"error\":{\"code\":403,\"message\":\"This service has been disabled in this account for violation of Terms of Service. Please submit an appeal to continue using this product.\",\"status\":\"PERMISSION_DENIED\",\"details\":[{\"@type\":\"type.googleapis.com/google.rpc.ErrorInfo\",\"reason\":\"TOS_VIOLATION\",\"domain\":\"cloudcode-pa.googleapis.com\",\"metadata\":{\"uiMessage\":\"true\",\"appeal_url\":\"https://forms.gle/hGzM9MEUv2azZsrb9\",\"appeal_url_link_text\":\"Submit Appeal\"}}]}}"
}

fn saved_account(fixture: Fixture) -> Dynamic {
  let assert Ok(creds) = read_file(fixture.home <> "/creds.json")
  let assert Ok(value) = json.parse(creds, decode.dynamic)
  let assert Ok(saved) =
    decode.run(
      value,
      decode.at(["accounts", "google-antigravity"], decode.dynamic),
    )
  case decode.run(saved, decode.list(decode.dynamic)) {
    Ok([first, ..]) -> first
    _ -> saved
  }
}

fn signature_refused() -> String {
  refused("invalid thought signature")
}

fn refused(message: String) -> String {
  json.to_string(
    json.object([
      #(
        "error",
        json.object([
          #("code", json.int(400)),
          #("message", json.string(message)),
          #("status", json.string("INVALID_ARGUMENT")),
        ]),
      ),
    ]),
  )
}

fn request(input: List(types.Input)) -> types.Request {
  types.Request(
    "unused",
    None,
    input,
    [
      types.Tool(
        "python",
        "run Python",
        json.object([#("type", json.string("object"))]),
        False,
      ),
    ],
    Some(1000),
    types.defaults,
  )
}

fn high(request: types.Request) -> types.Request {
  types.Request(
    ..request,
    options: types.Options(..request.options, effort: Some(types.High)),
  )
}

fn impatient(request: types.Request) -> types.Request {
  types.Request(
    ..request,
    options: types.Options(..request.options, patient: False),
  )
}

fn go(_: types.Event) -> types.Control {
  types.Continue
}

fn only(items: List(a)) -> a {
  let assert [item] = items
  item
}

// ---- reading what was sent ---------------------------------------------------

/// The request's identity: its cascade, trajectory and session number, after
/// checking the step and counter index it carries.
fn identity(sent: Sent, step: Int, index: Int) -> #(String, String, String) {
  let assert ["agent", cascade, timestamp, trajectory, number] =
    string.split(text_at(sent.body, ["requestId"]), "/")
  let assert Ok(time) = int.parse(timestamp)
  assert time > 0
  assert number == int.to_string(step)
  assert cascade != trajectory
  let labels = fn(name) { text_at(sent.body, ["request", "labels", name]) }
  assert labels("cascade_id") == cascade
  assert labels("trajectory_id") == trajectory
  assert labels("request_id") == trajectory <> "-" <> int.to_string(index)
  assert labels("last_step_index") == int.to_string(step - 1)
  #(cascade, trajectory, text_at(sent.body, ["request", "sessionId"]))
}

fn parts(body: Dynamic) -> List(Dynamic) {
  decode.run(
    body,
    decode.at(
      ["request", "contents"],
      decode.list(decode.at(["parts"], decode.list(decode.dynamic))),
    ),
  )
  |> result.unwrap([])
  |> list.flatten
}

fn tool_names(body: Dynamic) -> List(String) {
  decode.run(
    body,
    decode.at(
      ["request", "tools"],
      decode.list(decode.at(
        ["functionDeclarations"],
        decode.list(decode.at(["name"], decode.string)),
      )),
    ),
  )
  |> result.unwrap([])
  |> list.flatten
}

fn text_at(value: Dynamic, path: List(String)) -> String {
  decode.run(value, decode.at(path, decode.string)) |> result.unwrap("")
}

fn has(value: Dynamic, path: List(String)) -> Bool {
  result.is_ok(decode.run(value, decode.at(path, decode.dynamic)))
}

fn json_text(value: Dynamic) -> String {
  string.inspect(value)
}

fn header(sent: Sent, name: String) -> Result(String, Nil) {
  list.find(sent.headers, fn(pair) { string.lowercase(pair.0) == name })
  |> result.map(fn(pair) { pair.1 })
}

fn drain(subject: process.Subject(a), found: List(a)) -> List(a) {
  case process.receive(subject, 0) {
    Ok(value) -> drain(subject, [value, ..found])
    Error(_) -> list.reverse(found)
  }
}

fn next_request(scope: storage.Storage, session: String) -> List(Int) {
  storage.query(scope, fn(db) {
    albedo_sqlite.rows(
      "SELECT next_request FROM antigravity_request_state WHERE session=?",
      on: db,
      with: [sqlight.text(session)],
      expecting: decode.at([0], decode.int),
    )
  })
  |> result.unwrap([])
}

// ---- fixture -----------------------------------------------------------------

fn with_fixture(run: fn(Fixture) -> Nil) -> Nil {
  let home = scratch()
  let _ =
    write_file(
      home <> "/creds.json",
      "{\"accounts\":{\"google-antigravity\":[{\"type\":\"oauth\",\"access\":\""
        <> token
        <> "\",\"refresh\":\"fixture-refresh\",\"expires\":9999999999999,\"projectId\":\"fixture-project\",\"email\":\"fixture@example.invalid\",\"extension_metadata\":{\"keep\":true}}]}}",
    )
  let _ =
    write_file(
      home <> "/antigravity.json",
      json.to_string(
        json.object([
          #("version", json.string("2.32.1")),
          #(
            "models",
            json.array([gemini, claude <> "-low", claude <> "-high"], fn(name) {
              json.object([
                #("id", json.string(name)),
                #("name", json.string(name)),
                #("context", json.int(200_000)),
                #("output", json.int(8192)),
                #("images", json.bool(True)),
                #(
                  "modelEnum",
                  json.string(
                    "FIXTURE_"
                    <> string.uppercase(string.replace(name, "-", "_")),
                  ),
                ),
              ])
            }),
          ),
          #("renamed", json.object([])),
        ]),
      ),
    )
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [])
  let fixture =
    Fixture(
      home,
      host,
      counter_scope(host),
      process.new_subject(),
      process.new_subject(),
    )
  run(fixture)
  assert drain(fixture.answers, []) == [] as "a scripted answer was not used"
  runtime.stop(host)
  let _ = del_dir_r(home)
  Nil
}

fn counter_scope(host: runtime.Runtime) -> storage.Storage {
  let scope = storage.new(runtime.ledger(host), "antigravity", counter.tables)
  let assert Ok(_) = storage.query(scope, counter_sql.initialise_schema)
  scope
}

fn scratch() -> String {
  let home =
    "/tmp/albedo-antigravity-upstream-"
    <> int.to_string(int.absolute_value(unique_integer()))
  let _ = make_dir(home)
  home
}

@external(erlang, "erlang", "unique_integer")
fn unique_integer() -> Int

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file(path: String, text: String) -> Dynamic

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(String, Dynamic)

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic
