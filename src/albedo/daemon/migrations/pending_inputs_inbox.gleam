//// Inputs that waited in `pending_inputs`, before the inbox held every input,
//// become inbox rows carrying their submission. A child's first task already
//// had its letter there, so that row gains the submission instead. Waiting
//// rows from before the queue had an order are numbered by arrival.

import albedo/daemon/turn
import albedo/harness/sdk/letter
import albedo/harness/sdk/store
import gleam/dynamic/decode
import gleam/list
import gleam/result
import sqlight

pub fn run(ledger: store.Store) -> Result(Nil, String) {
  store.query(ledger, fn(db) { store.transaction(db, fn() { move_in(db) }) })
}

/// Also run after a session moved here from a daemon that still kept them.
pub fn move_in(db: sqlight.Connection) -> Result(Nil, String) {
  use waiting <- result.try(
    store.rows(
      db,
      "SELECT p.operation_id,p.session,p.payload,p.accepted_at,EXISTS(SELECT 1 FROM mail m WHERE m.id=p.operation_id) FROM pending_inputs p ORDER BY p.seq",
      [],
      {
        use id <- decode.field(0, decode.string)
        use session <- decode.field(1, decode.string)
        use payload <- decode.field(2, decode.bit_array)
        use accepted_at <- decode.field(3, decode.int)
        use stored <- decode.field(4, sqlight.decode_bool())
        decode.success(#(id, session, payload, accepted_at, stored))
      },
    ),
  )
  use _ <- result.try(
    list.try_each(waiting, fn(row) {
      let #(id, session, payload, accepted_at, stored) = row
      let #(display, kind) = submission_row(payload)
      case stored {
        True ->
          store.run(
            db,
            "UPDATE mail SET display=?,payload=?,delivery_owner='mail' WHERE id=?",
            [
              sqlight.text(display),
              sqlight.blob(payload),
              sqlight.text(id),
            ],
          )
        False ->
          store.run(
            db,
            "INSERT INTO mail(id,recipient,sender_name,kind,body,created_at,display,payload,deliver) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,CASE ?4 WHEN 'acp' THEN 'alone' ELSE 'steer' END)",
            [
              sqlight.text(id),
              sqlight.text(session),
              sqlight.text("you"),
              sqlight.text(kind),
              sqlight.text(display),
              sqlight.int(accepted_at),
              sqlight.text(display),
              sqlight.blob(payload),
            ],
          )
      }
    }),
  )
  store.exec(
    db,
    "DELETE FROM pending_inputs; UPDATE mail SET delivery_owner='mail' WHERE delivery_owner='input'; UPDATE mail SET position=(SELECT count(*) FROM mail o WHERE o.recipient=mail.recipient AND o.delivered_at IS NULL AND o.dropped_at IS NULL AND (o.created_at<mail.created_at OR (o.created_at=mail.created_at AND o.id<=mail.id))) WHERE delivered_at IS NULL AND dropped_at IS NULL AND recipient IN (SELECT recipient FROM mail WHERE delivered_at IS NULL AND dropped_at IS NULL AND position=0);",
  )
}

/// The saved submission's display text and the inbox kind it is stored as.
fn submission_row(payload: BitArray) -> #(String, String) {
  let submission = turn.decode(payload)
  let kind = case submission.source {
    turn.Acp -> "acp"
    turn.Continue -> "continue"
    turn.Mail(kind: letter.Task, ..) -> "task"
    _ -> "chat"
  }
  #(submission.display, kind)
}
