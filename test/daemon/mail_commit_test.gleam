/// E2E cannot pause admission just before its transaction; this catches close winning that race.
import albedo/daemon/conversation
import albedo/daemon/family
import albedo/daemon/mail
import albedo/harness/runtime
import albedo/harness/sdk/family as families
import albedo/harness/sdk/letter as mail_value
import albedo/harness/sdk/session_info
import albedo/harness/sdk/settings
import albedo/harness/sdk/storage
import albedo/harness/sdk/store
import albedo/openai_api/types
import gleam/dynamic/decode
import gleam/option.{None, Some}
import gleeunit/should

@external(erlang, "albedo_runtime_test_support", "temporary_database")
fn temporary_database() -> String

@external(erlang, "albedo_runtime_test_support", "cleanup")
fn cleanup(path: String) -> Nil

pub fn close_before_mail_commit_rolls_back_turn_and_preserves_letter_test() -> Nil {
  let path = temporary_database()
  let assert Ok(host) = runtime.start(path)
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = families.initialise(storage.host(ledger))
  let assert Ok(_) = mail.initialise(ledger)
  let parent =
    session_info.Info(
      "parent",
      "parent",
      "/tmp",
      "provider",
      "model",
      types.Responses,
      session_info.Idle,
      None,
      None,
      False,
      None,
    )
  let assert Ok(_) = conversation.create(ledger, parent)
  let assert Ok(_) =
    conversation.create(ledger, session_info.Info(..parent, id: "child"))
  let assert Ok(_) =
    store.query(ledger, fn(connection) {
      family.link_in(
        connection,
        "child",
        "parent",
        "child",
        family.Limits(settings.Limited(12), settings.Limited(3)),
      )
    })
  let assert Ok(_) =
    mail.post(
      ledger,
      "closed-letter",
      "child",
      Some("parent"),
      "parent",
      mail_value.Task,
      "task",
    )
  let assert Ok(open_letter) =
    mail.post(
      ledger,
      "open-letter",
      "parent",
      None,
      "outside",
      mail_value.Message,
      "open",
    )
  let assert Ok(_) = family.close(ledger, "child")

  // This is the commit an already-admitted letter would attempt after close.
  conversation.commit_operations(
    ledger,
    "child",
    [types.User("task")],
    session_info.Model,
    None,
    ["closed-letter"],
    [],
    [],
    [],
    "turn",
    "/tmp",
    [],
  )
  |> should.equal(Error("session is closed"))
  conversation.load(ledger, "child") |> should.equal(Ok([]))
  mail.undelivered(ledger, "closed-letter") |> should.be_true
  store.read(
    ledger,
    "SELECT count(*) FROM input_turns",
    [],
    decode.field(0, decode.int, decode.success),
  )
  |> should.equal(Ok([0]))
  // Closed recipients are left out of the dispatcher's work.
  mail.recipients(ledger) |> should.equal(Ok([open_letter.recipient]))

  // The closed family flag does not prohibit manual chat with no letters.
  conversation.commit(
    ledger,
    "child",
    [types.User("manual")],
    session_info.Idle,
  )
  |> should.be_ok
  mail.undelivered(ledger, "closed-letter") |> should.be_true
  runtime.stop(host)
  cleanup(path)
}
