//// A failed child must never reach its parent as a raw provider error, and
//// children failing together must merge into one input whose commit
//// positions stay inside the accepted rows; an end-to-end run cannot make
//// ten providers fail in the same instant.

import albedo/daemon/child_failure
import albedo/daemon/mail
import albedo/daemon/operations
import albedo/daemon/session_submission
import albedo/daemon/turn
import albedo/harness/sdk/letter as mail_value
import albedo/openai_api/types
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit/should

const rate_limited =
  "HttpError(429, \"{\"type\":\"error\",\"error\":{\"type\":\"rate_limit_error\",\"message\":\"This request would exceed your rate limit\"}}\")"

fn plain(text: String) -> Nil {
  string.contains(text, "HttpError") |> should.be_false
  string.contains(text, "run failed") |> should.be_false
  string.contains(text, "{\"") |> should.be_false
}

pub fn a_rate_limit_reads_plainly_test() -> Nil {
  let text = child_failure.format(rate_limited, None)
  plain(text)
  text
  |> should.equal(
    "agent stopped due to rate limit (its provider does not have enough usage room right now).",
  )
}

pub fn a_quota_error_says_the_quota_is_spent_test() -> Nil {
  let text =
    child_failure.format(
      "HttpError(429, \"{\"error\":{\"type\":\"insufficient_quota\",\"message\":\"You exceeded your current quota\"}}\")",
      None,
    )
  plain(text)
  text
  |> should.equal(
    "agent stopped because its provider's quota does not have enough usage left.",
  )
  child_failure.classify("Provider limit reached: RESOURCE_EXHAUSTED").0
  |> should.equal(child_failure.RateLimit)
  child_failure.classify("HttpError(402, \"payment required\")").0
  |> should.equal(child_failure.Quota)
}

pub fn credentials_timeouts_and_outages_are_named_test() -> Nil {
  child_failure.classify("Mistral rejected the credential; run /login").0
  |> should.equal(child_failure.Credential)
  child_failure.classify("HttpError(403, \"nope\")").0
  |> should.equal(child_failure.Credential)
  child_failure.classify("Timeout(FirstByte, 60000)").0
  |> should.equal(child_failure.Timeout)
  child_failure.classify("the provider timed out").0
  |> should.equal(child_failure.Timeout)
  child_failure.classify("HttpError(529, \"Overloaded\")").0
  |> should.equal(child_failure.Unavailable)
  child_failure.classify("ConnectionError(\"closed\")").0
  |> should.equal(child_failure.Unavailable)
}

pub fn an_unknown_error_is_cleaned_to_one_short_line_test() -> Nil {
  let json =
    child_failure.format(
      "HttpError(400, \"{\"error\":{\"message\":\"context window\\nis full\"}}\")",
      None,
    )
  json
  |> should.equal("agent stopped due to an error (context window is full).")
  child_failure.format("ProviderError(\"the model refused\")", None)
  |> should.equal("agent stopped due to an error (the model refused).")
  let long = child_failure.format(string.repeat("word ", 100), None)
  { string.length(long) < 260 } |> should.be_true
  string.contains(long, "\n") |> should.be_false
}

pub fn last_words_follow_the_reason_test() -> Nil {
  let text = child_failure.format(rate_limited, Some("half way through"))
  string.contains(text, "\n\nLast message before stopping:\nhalf way through")
  |> should.be_true
  child_failure.is_failure(text) |> should.be_true
  child_failure.is_failure("answered: map every wake path") |> should.be_false
}

fn letter(id: String, agent: String, error: String) -> turn.Submission {
  let text =
    "<mail id=\""
    <> id
    <> "\" from=\""
    <> agent
    <> "\" session=\"s-"
    <> id
    <> "\" kind=\"unreviewed\">\n"
    <> child_failure.format(error, None)
    <> "\n</mail>"
  turn.Submission(
    text,
    text,
    id,
    turn.Mail(id, mail_value.Answer(unreviewed: True)),
    [],
    None,
    None,
    None,
    [],
  )
}

fn chat(text: String) -> turn.Submission {
  turn.Submission(text, text, "", turn.Chat, [], None, None, None, [])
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
        rate_limited,
      )
    })
  let submissions =
    list.flatten([
      [chat("hello")],
      rate,
      [letter("u1", "worker-3", "ProviderError(\"disk on fire\")")],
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
  plain(summary)
  string.starts_with(summary, "<mail id=\"r1\"") |> should.be_true
  mail.is_mail(summary) |> should.be_true
}

pub fn merged_letters_commit_at_the_shared_row_test() -> Nil {
  let submissions = [
    letter("a", "one", rate_limited),
    chat("between"),
    letter("b", "two", rate_limited),
  ]
  session_submission.inputs(submissions) |> list.length |> should.equal(2)
  let commits = session_submission.commits(submissions, 3)
  list.map(commits, offset) |> should.equal([Some(3), Some(3)])
  list.map(commits, fn(commit) { commit.id }) |> should.equal(["a", "b"])
  session_submission.shells(submissions, 3) |> should.equal([])
}

pub fn a_lone_failure_is_left_alone_test() -> Nil {
  let submissions = [letter("a", "one", rate_limited), chat("next")]
  let inputs = session_submission.inputs(submissions)
  let assert [first, types.User("next")] = inputs
  first
  |> should.equal(session_submission.input(letter("a", "one", rate_limited)))
  session_submission.commits(submissions, 0)
  |> list.map(offset)
  |> should.equal([Some(0)])
}
