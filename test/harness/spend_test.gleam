import albedo/harness/sdk/session_info

// A session's spend is the total of its request rows, per statement, and it
// belongs to the session rather than to a call or to a model: it must survive
// an extension reload, and it must count the calls that no turn committed (a
// summarizer, a cache-warming ping, a retried attempt). The E2E provider
// reports one figure for one model, so the rest is here.
import albedo/daemon/conversation
import albedo/daemon/requests
import albedo/daemon/stream_trace
import albedo/daemon/usage
import albedo/harness/runtime
import albedo/harness/sdk/request_history
import albedo/openai_api/types
import gleam/option.{type Option, None, Some}
import gleeunit/should

@external(erlang, "albedo_runtime_test_support", "temporary_database")
fn temporary_database() -> String

@external(erlang, "albedo_runtime_test_support", "cleanup")
fn cleanup(path: String) -> Nil

fn session() -> conversation.Info {
  session_info.Info(
    "s",
    "new session",
    "/tmp",
    "claude",
    "opus",
    types.Responses,
    session_info.Idle,
    None,
    None,
    False,
    None,
  )
}

fn call(
  kind: requests.Kind,
  model: String,
  figures: Option(types.Cost),
) -> requests.Call {
  requests.Call(
    "s",
    kind,
    "profile",
    "provider",
    None,
    model,
    None,
    0,
    1,
    requests.Completed,
    None,
    request_history.Prefix("head", 1, Some(0), None, None),
    [],
    "run",
    "",
    stream_trace.Streamed(None, 0, 0, 0),
    stream_trace.Reported(None, None, None, None, None, None, figures),
  )
}

fn charged(usd: Float) -> Option(types.Cost) {
  Some(types.Cost(charged_usd: Some(usd), counted_usd: None, listed_usd: None))
}

fn counted(usd: Float) -> Option(types.Cost) {
  Some(types.Cost(charged_usd: None, counted_usd: Some(usd), listed_usd: None))
}

fn spent(
  charged_usd: Option(Float),
  counted_usd: Option(Float),
) -> Result(Option(types.Cost), String) {
  Ok(
    Some(types.Cost(
      charged_usd: charged_usd,
      counted_usd: counted_usd,
      listed_usd: None,
    )),
  )
}

/// Every row adds its figures to its own statement, whichever model served it
/// and whether or not a turn committed it, and a call that names no figure adds
/// nothing. A reload clears the measurement of the last call and keeps the
/// total.
pub fn a_sessions_spend_counts_every_call_and_survives_a_reload_test() -> Nil {
  let path = temporary_database()
  let assert Ok(host) = runtime.start(path)
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = conversation.create(ledger, session())
  let record = fn(kind, model, figures) {
    let assert Ok(_) = requests.record(ledger, call(kind, model, figures))
    Nil
  }
  record(requests.Turn, "claude-haiku-5.5", counted(0.5))
  // Another model adds to the same total.
  record(requests.Turn, "deepseek-v4.1-flash", charged(0.25))
  // A summarizer call, and a retried attempt, cost money that no turn recorded.
  record(requests.Summarizer, "claude-haiku-5.5", charged(0.125))
  record(requests.Background, "claude-haiku-5.5", None)
  conversation.load_spend(ledger, "s")
  |> should.equal(spent(Some(0.375), Some(0.5)))

  // A reload clears the measurement of the last call, because the prompt that
  // it describes changed. The total stays, so a client that reconnects still
  // shows the cost of the session without a call to ask.
  let metadata = usage.Metadata("opus", 1, None, None, None, None, None)
  let assert Ok(_) = conversation.record_usage(ledger, "s", metadata)
  conversation.load_usage(ledger, "s") |> should.equal(Ok(Some(metadata)))
  let assert Ok(_) = conversation.clear_usage(ledger, "s")
  conversation.load_usage(ledger, "s") |> should.equal(Ok(None))
  conversation.load_spend(ledger, "s")
  |> should.equal(spent(Some(0.375), Some(0.5)))

  record(requests.Turn, "opus", charged(0.5))
  conversation.load_spend(ledger, "s")
  |> should.equal(spent(Some(0.875), Some(0.5)))
  runtime.stop(host)
  cleanup(path)
}
