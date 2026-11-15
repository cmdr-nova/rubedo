import albedo/harness/extensions/paperclips/ledger
import albedo/harness/sdk/input
import albedo/harness/sdk/storage
import gleam/int
import gleam/option.{None, Some}
import gleam/result

/// Persistence precedes this best-effort notification in both adapters.
pub fn reply(
  db: storage.Storage,
  inbox: input.Inbox,
  vent: ledger.Vent,
  answer: String,
) -> Result(Bool, String) {
  case vent.session {
    None -> Error("the vent records no session to answer")
    Some(session) ->
      inbox.post(
        storage.ledger(db),
        input.note(
          session,
          "paperclips",
          "answered vent #" <> int.to_string(vent.id),
          "<system-note>The user read your vent #"
            <> int.to_string(vent.id)
            <> " ("
            <> vent.message
            <> ") and answers: "
            <> answer
            <> "</system-note>",
        ),
      )
      |> result.map_error(input.refused_text)
  }
}
