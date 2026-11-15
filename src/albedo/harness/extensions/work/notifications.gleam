import albedo/harness/extensions/work/ledger
import albedo/harness/sdk/input
import albedo/harness/sdk/storage
import gleam/int

/// Tells `session` the user changed one of its work items.
pub fn queue(
  scope: storage.Storage,
  inbox: input.Inbox,
  session: String,
  item: ledger.Item,
  verb: String,
) -> Result(Bool, input.Refused) {
  inbox.post(
    storage.ledger(scope),
    input.note(
      session,
      "work",
      verb <> " work item " <> item.title,
      "<system-note>The user "
        <> verb
        <> " work item #"
        <> int.to_string(item.id)
        <> " · "
        <> item.title
        <> " (status "
        <> ledger.status_name(item.status)
        <> ") in the shared work ledger.</system-note>",
    ),
  )
}
