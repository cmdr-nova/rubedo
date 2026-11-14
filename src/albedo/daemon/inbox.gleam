//// The inbox as a session's queue: the submission each waiting row delivers,
//// and the rows an input that is more than a letter is stored as. Storage
//// itself is `mail`'s.

import albedo/daemon/mail
import albedo/daemon/session_submission
import albedo/daemon/store
import albedo/daemon/turn.{type Submission, Submission}
import albedo/daemon/usage
import albedo/harness/sdk/letter.{type Letter, Letter} as mail_value
import albedo/harness/sdk/queue
import albedo/openai_api/types
import albedo/text_scalars
import gleam/bool
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import sqlight

/// The submission a plain letter delivers.
pub fn letter_submission(letter: Letter) -> Submission {
  Submission(
    mail.display(letter),
    mail.text(letter),
    letter.id,
    turn.Mail(letter.id, letter.kind),
    [],
    Some(letter.id),
    None,
    None,
    [],
  )
}

/// The submission a waiting row delivers: the one it carries, or the one its
/// letter makes.
pub fn submission(row: mail.Waiting) -> Submission {
  case row.payload {
    Some(payload) -> session_submission.decode(payload)
    None -> letter_submission(row.letter)
  }
}

/// The row `submission` is stored as in `session`'s inbox, under its own id,
/// shown in the queue as from `sender_name`. Shell receipts and the restart
/// notice are not stored.
pub fn letter(
  session: String,
  sender_name: String,
  submission: Submission,
) -> Result(Letter, String) {
  use id <- result.try(option.to_result(
    submission.submission_id,
    "the input has no inbox id",
  ))
  use kind <- result.try(kind(submission.source))
  Ok(Letter(
    id,
    session,
    None,
    sender_name,
    kind,
    submission.display,
    usage.now(),
  ))
}

fn kind(source: turn.Source) -> Result(mail_value.Kind, String) {
  case source {
    turn.Chat -> Ok(mail_value.Input(mail_value.Typed))
    turn.Continue -> Ok(mail_value.Input(mail_value.Continued))
    turn.Acp -> Ok(mail_value.Input(mail_value.Editor))
    turn.Mail(_, kind) -> Ok(kind)
    turn.Note(_) -> Ok(mail_value.Event(mail_value.WithNextTurn))
    turn.JobWake -> Ok(mail_value.Event(mail_value.AfterTurn))
    turn.Shell(_) -> Error("a shell receipt is not stored in the inbox")
  }
}

/// Store `submission` at the back of `session`'s queue; the caller hands it
/// to the session after.
pub fn post(
  db: store.Store,
  session: String,
  sender_name: String,
  submission: Submission,
) -> Result(Submission, String) {
  use stored <- result.try(
    store.query(db, insert(_, session, sender_name, submission)),
  )
  case stored {
    True -> Ok(submission)
    False -> Error("recipient's inbox is full")
  }
}

/// `post` inside the caller's transaction; False when the inbox is full. One
/// the session could never admit is refused here.
pub fn insert(
  connection: sqlight.Connection,
  session: String,
  sender_name: String,
  submission: Submission,
) -> Result(Bool, String) {
  use <- bool.guard(
    !turn.bounded(submission),
    Error("prompt or activation exceeds its bounded size"),
  )
  use letter <- result.try(letter(session, sender_name, submission))
  mail.insert_carrying(
    connection,
    letter,
    submission.display,
    session_submission.encode(submission),
  )
}

/// The longest text the queue shows of one row, in Unicode scalars.
const preview_scalars = 500

/// The first `limit` items of `session`'s queue, in the order it will be read,
/// and how many wait in all.
pub fn items(
  db: store.Store,
  session: String,
  limit: Int,
) -> Result(#(List(queue.Item), Int), String) {
  use rows <- result.try(mail.queued_first(db, session, limit))
  use total <- result.map(mail.waiting_count(db, session))
  #(list.map(rows, item), total)
}

fn item(row: mail.Waiting) -> queue.Item {
  let submission = submission(row)
  let text = text_scalars.take(submission.display, preview_scalars)
  queue.Item(
    id: row.letter.id,
    kind: mail.kind_name(row.letter.kind),
    source: turn.source_name(submission.source),
    from: row.letter.sender_name,
    sender: row.letter.sender,
    delivery: turn.delivery_name(submission),
    text: text,
    text_truncated: text != submission.display,
    images: list.map(submission.images, fn(image) {
      let #(mime_type, width, height, bytes) = types.image_meta(image)
      queue.Image(mime_type, width, height, bytes)
    }),
    files: list.map(submission.files, fn(file) {
      queue.File(file.name, file.bytes)
    }),
    created_at: row.letter.created_at,
    position: row.position,
    attempts: row.attempts,
    last_error: row.last_error,
  )
}
