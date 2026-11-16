//// A failed child must never reach its parent as a raw provider error, and
//// children failing together must merge into one input whose commit
//// positions stay inside the accepted rows; an end-to-end run cannot make
//// ten providers fail in the same instant.

import albedo/daemon/child_failure
import albedo/daemon/operations
import albedo/daemon/session_submission
import albedo/daemon/turn
import albedo/harness/loop
import albedo/harness/sdk/letter as mail_value
import albedo/openai_api/types
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit/should

fn refused(reason: types.Refusal, status: Int) -> loop.Failure {
  loop.ProviderFailed(
    types.Refused(reason, Some(status), "provider words"),
    "explained",
  )
}

fn limit(lasting: option.Option(types.Limit)) -> types.Refusal {
  types.RateLimited(types.RateLimit(lasting, None, None))
}

pub fn refusals_read_as_their_reason_test() -> Nil {
  child_failure.reason(refused(limit(None), 429))
  |> should.equal(mail_value.RateLimited)
  child_failure.reason(refused(limit(Some(types.Brief)), 429))
  |> should.equal(mail_value.RateLimited)
  child_failure.reason(refused(limit(Some(types.Lasting)), 429))
  |> should.equal(mail_value.QuotaSpent)
  child_failure.reason(refused(types.AccountBlocked(types.OutOfCredit), 402))
  |> should.equal(mail_value.QuotaSpent)
  child_failure.reason(refused(types.CredentialRejected, 401))
  |> should.equal(mail_value.CredentialRefused)
  child_failure.reason(refused(types.AccountBlocked(types.NotEntitled), 403))
  |> should.equal(mail_value.CredentialRefused)
  child_failure.reason(refused(types.Unavailable, 529))
  |> should.equal(mail_value.ProviderUnavailable)
  child_failure.reason(loop.ProviderFailed(
    types.Timeout(types.AwaitingFirstEvent, 60_000),
    "x",
  ))
  |> should.equal(mail_value.TimedOut)
  child_failure.reason(loop.ProviderFailed(types.ConnectionError("closed"), "x"))
  |> should.equal(mail_value.ProviderUnavailable)
}

pub fn a_rate_limit_reads_plainly_test() -> Nil {
  child_failure.format(mail_value.RateLimited, None)
  |> should.equal(
    "agent stopped due to rate limit (its provider does not have enough usage room right now).",
  )
  child_failure.format(mail_value.QuotaSpent, None)
  |> should.equal(
    "agent stopped because its provider's quota does not have enough usage left.",
  )
}

pub fn an_unknown_error_is_one_short_line_test() -> Nil {
  child_failure.reason(loop.RunFailed("context window\nis full"))
  |> should.equal(mail_value.Errored("context window is full"))
  child_failure.reason(refused(types.Rejected, 400))
  |> should.equal(mail_value.Errored("explained"))
  let assert mail_value.Errored(long) =
    child_failure.reason(loop.RunFailed(string.repeat("word ", 100)))
  { string.length(long) < 200 } |> should.be_true
  string.contains(long, "\n") |> should.be_false
}

pub fn last_words_follow_the_reason_test() -> Nil {
  child_failure.format(mail_value.RateLimited, Some("half way through"))
  |> string.contains("\n\nLast message before stopping:\nhalf way through")
  |> should.be_true
}

fn letter(
  id: String,
  agent: String,
  reason: mail_value.StopReason,
) -> turn.Submission {
  let text =
    "<mail id=\""
    <> id
    <> "\" from=\""
    <> agent
    <> "\" session=\"s-"
    <> id
    <> "\" kind=\"unreviewed\">\n"
    <> child_failure.format(reason, None)
    <> "\n</mail>"
  turn.Submission(
    text,
    text,
    id,
    turn.Mail(id, mail_value.Stopped(agent, reason)),
    [],
    None,
    None,
    None,
    [],
    None,
  )
}

fn chat(text: String) -> turn.Submission {
  turn.Submission(text, text, "", turn.Chat, [], None, None, None, [], None)
}

fn offset(commit: operations.Commit) -> option.Option(Int) {
  commit.offset
}

pub fn simultaneous_failures_become_one_input_test() -> Nil {
  let rate =
    list.repeat(Nil, 10)
    |> list.index_map(fn(_, index) {
      let n = index + 1
      letter(
        "r" <> int.to_string(n),
        "scout-" <> int.to_string(n),
        mail_value.RateLimited,
      )
    })
  let submissions =
    list.flatten([
      [chat("hello")],
      rate,
      [letter("u1", "worker-3", mail_value.Errored("disk on fire"))],
      [chat("and then")],
    ])
  let inputs = session_submission.inputs(submissions)
  list.length(inputs) |> should.equal(3)
  let assert [types.User("hello"), types.User(summary), types.User("and then")] =
    inputs
  string.contains(summary, "10 stopped due to rate limit (scout-1, scout-2")
  |> should.be_true
  string.contains(
    summary,
    "1 stopped due to unknown error (worker-3: disk on fire)",
  )
  |> should.be_true
  string.starts_with(summary, "<mail id=\"r1\"") |> should.be_true
  string.ends_with(summary, "</mail>") |> should.be_true
}

pub fn merged_letters_commit_at_the_shared_row_test() -> Nil {
  let submissions = [
    letter("a", "one", mail_value.RateLimited),
    chat("between"),
    letter("b", "two", mail_value.RateLimited),
  ]
  session_submission.inputs(submissions) |> list.length |> should.equal(2)
  let commits = session_submission.commits(submissions, 3)
  list.map(commits, offset) |> should.equal([Some(3), Some(3)])
  list.map(commits, fn(commit) { commit.id }) |> should.equal(["a", "b"])
  session_submission.shells(submissions, 3) |> should.equal([])
}

pub fn a_lone_failure_is_left_alone_test() -> Nil {
  let lone = letter("a", "one", mail_value.RateLimited)
  let submissions = [lone, chat("next")]
  let inputs = session_submission.inputs(submissions)
  let assert [first, types.User("next")] = inputs
  first |> should.equal(session_submission.input(lone))
  session_submission.commits(submissions, 0)
  |> list.map(offset)
  |> should.equal([Some(0)])
}
