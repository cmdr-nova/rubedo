//// Checklist items of moved sessions. The items travel with their session,
//// renumbered after the target's own, and the imported session hears which
//// open items came with it as the import goes live.

import albedo_ext_checklist/ledger
import albedo_sdk/input
import albedo_sdk/transfer.{RowId, Shift, Table}
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import sqlight

pub fn adapter() -> transfer.Adapter {
  transfer.Adapter(
    ..transfer.declare(
      "checklist",
      [
        Table("checklist_items", 1, transfer.session_scope),
      ],
      [],
    ),
    // `id` is the table's INTEGER PRIMARY KEY: the target numbers imported
    // rows after its own, so they cannot collide with its sessions' items.
    shifts: [Shift("checklist_items", "id", RowId("checklist_items"))],
    activate:,
  )
}

/// Tells each imported session with open items that they came along. The
/// note is keyed per session with `Latest`, so a retried activation
/// replaces a note still waiting instead of adding a second one.
fn activate(
  context: transfer.Activation,
  db: sqlight.Connection,
) -> Result(List(String), String) {
  use _ <- result.map(
    list.try_each(context.sessions, fn(session) {
      activate_session(context, db, session)
    }),
  )
  []
}

fn activate_session(
  context: transfer.Activation,
  db: sqlight.Connection,
  session: String,
) -> Result(Nil, String) {
  use open <- result.try(ledger.open_in(db, session))
  case open {
    [] -> Ok(Nil)
    _ -> {
      let lines =
        list.map(open, fn(item) {
          "- #" <> int.to_string(item.id) <> " " <> item.text
        })
      let text =
        "This session moved to another daemon. Its open checklist items came with it, renumbered:\n"
        <> string.join(lines, "\n")
      let display =
        int.to_string(list.length(open)) <> " open checklist items moved"
      input.Input(
        ..input.note(session, "checklist", display, text),
        key: input.Latest("checklist:moved:" <> session),
      )
      |> context.inbox.post_in(db, _)
      |> result.replace(Nil)
      |> result.try_recover(fn(refused) {
        case refused {
          // The note is a courtesy: a full inbox must not fail the move.
          input.Full -> Ok(Nil)
          input.Failed(reason) -> Error(reason)
        }
      })
    }
  }
}
