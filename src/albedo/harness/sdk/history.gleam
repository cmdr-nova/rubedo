//// Bounded observations of durable session history. The daemon owns the
//// writes; these reads only observe committed rows. Callers keep the captured
//// boundary through every related range read.

import albedo/harness/sdk/image_fit
import albedo/harness/sdk/images
import albedo/harness/sdk/session_info.{Info}
import albedo/harness/sdk/storage
import albedo/harness/sdk/store
import albedo/harness/sdk/transcript.{
  Continue, ImageBefore, ImageFound, Snapshot, SourceStats, Stop,
}
import albedo/harness/sdk/transcript_codec
import albedo/openai_api/types
import gleam/bool
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import sqlight

pub type Info =
  session_info.Info

pub type Snapshot =
  transcript.Snapshot

pub type SourceStats =
  transcript.SourceStats

pub type FoldStep(a) =
  transcript.FoldStep(a)

pub type UploadedImage =
  transcript.UploadedImage

/// What `info_decoder` reads. A name someone gave the session outranks the
/// title its latest message suggests.
pub const info_columns =
  "id,COALESCE(NULLIF(name,''),NULLIF(title,''),'new session'),cwd,COALESCE(provider,''),model,protocol,stage,last_assistant_at,effort,fast,cyber_access"

/// Decodes `info_columns`.
pub fn info_decoder() -> decode.Decoder(Info) {
  use id <- decode.field(0, decode.string)
  use title <- decode.field(1, decode.string)
  use cwd <- decode.field(2, decode.string)
  use provider <- decode.field(3, decode.string)
  use model <- decode.field(4, decode.string)
  use protocol <- decode.field(5, decode.string)
  use stage <- decode.field(6, decode.string)
  use last_assistant_at <- decode.field(7, decode.optional(decode.int))
  use effort <- decode.field(8, decode.optional(decode.string))
  use fast <- decode.field(9, sqlight.decode_bool())
  use cyber_access <- decode.field(10, decode.optional(decode.string))
  decode.success(Info(
    id,
    title,
    cwd,
    provider,
    model,
    case protocol {
      "responses" -> types.Responses
      _ -> types.ChatCompletions
    },
    // An unrecognised stored stage is treated as a turn that did not finish.
    session_info.parse_stage(stage) |> result.unwrap(session_info.Interrupted),
    last_assistant_at,
    effort,
    fast,
    cyber_access,
  ))
}

/// Session metadata without allocating or waking a runtime.
pub fn get(ledger: storage.Storage, session: String) -> Result(Info, String) {
  use found <- result.try(find(ledger, session))
  option.to_result(found, "session not found")
}

/// Session metadata, or None when absent or still importing.
pub fn find(
  ledger: storage.Storage,
  session: String,
) -> Result(Option(Info), String) {
  use _ <- result.try(permitted(ledger, "get", session))
  storage.snapshot(ledger, find_in(_, session))
}

/// `find` inside a query the caller already holds. Only core calls this: it
/// reads through a raw connection, which no capability check covers, so the
/// `albedo_extension_raw_store` lint refuses it in extension code.
pub fn find_in(
  db: sqlight.Connection,
  id: String,
) -> Result(Option(Info), String) {
  use rows <- result.map(store.rows(
    db,
    "SELECT "
      <> info_columns
      <> " FROM sessions WHERE id=? AND stage!="
      <> session_info.stage_sql(session_info.Importing),
    [sqlight.text(id)],
    info_decoder(),
  ))
  list.first(rows) |> option.from_result
}

/// `get` inside a query the caller already holds. A session a transfer is
/// still importing is not found until it activates.
/// Only core calls this: it reads through a raw connection, which no
/// capability check covers, so the `albedo_extension_raw_store` lint
/// refuses it in extension code.
pub fn read_info(db: sqlight.Connection, id: String) -> Result(Info, String) {
  use found <- result.try(find_in(db, id))
  option.to_result(found, "session not found")
}

/// Sessions in workspace activity order, with the family display name ("" for
/// a root). An empty workspace includes all sessions; importing sessions are
/// excluded. Optional filters retain open (including idle) sessions and roots
/// without family membership, before a caller searches or paginates.
pub fn sessions(
  ledger: storage.Storage,
  workspace: String,
  open_only: Bool,
  top_level_only: Bool,
) -> Result(List(#(Info, String)), String) {
  use _ <- result.try(storage.permit(
    ledger,
    "albedo/harness/sdk/history",
    "sessions",
  ))
  // A family row owns child closure; roots fall back to peer closure.
  storage.read(
    ledger,
    "SELECT "
      <> info_columns
      <> ",COALESCE((SELECT name FROM session_family WHERE session=sessions.id),'') FROM sessions WHERE stage!="
      <> session_info.stage_sql(session_info.Importing)
      <> " AND (?='' OR cwd=?)"
      <> case open_only {
      True ->
        " AND COALESCE((SELECT closed_at IS NULL FROM session_family WHERE session=sessions.id),peer_closed_at IS NULL)"
      False -> ""
    }
      <> case top_level_only {
      True ->
        " AND NOT EXISTS (SELECT 1 FROM session_family WHERE session=sessions.id)"
      False -> ""
    }
      <> " ORDER BY activity_seq DESC,rowid DESC",
    [sqlight.text(workspace), sqlight.text(workspace)],
    {
      use info <- decode.then(info_decoder())
      // info_columns has 11 fields; the appended family name follows cyber_access.
      use name <- decode.field(11, decode.string)
      decode.success(#(info, name))
    },
  )
}

/// The editor identity recorded for the session, without resolving its lease:
/// the overlay identities an ACP session requires, as stored JSON, or None
/// when the session is not an ACP session.
pub fn acp_marker(
  ledger: storage.Storage,
  session: String,
) -> Result(Option(String), String) {
  use _ <- result.try(permitted(ledger, "acp_marker", session))
  storage.snapshot(ledger, fn(db) {
    store.rows(
      db,
      "SELECT acp, acp_overlay_identities FROM sessions WHERE id=?",
      [sqlight.text(session)],
      {
        use acp <- decode.field(0, decode.int)
        use identities <- decode.field(1, decode.string)
        decode.success(#(acp, identities))
      },
    )
  })
  |> result.map(fn(rows) {
    case rows {
      [#(1, identities)] -> Some(identities)
      _ -> None
    }
  })
}

const snapshot_sql =
  "SELECT COALESCE((SELECT MAX(seq) FROM transcript WHERE session=?),0),COALESCE((SELECT MAX(rowid) FROM continuation_markers WHERE session=?),0)"

fn snapshot_decoder(session: String) -> decode.Decoder(Snapshot) {
  use upper <- decode.field(0, decode.int)
  use continuation_upper <- decode.field(1, decode.int)
  decode.success(Snapshot(session, upper, continuation_upper))
}

/// Capture this session's transcript and continuation append boundaries.
/// Reuse the returned snapshot for related reads instead of recapturing it.
pub fn snapshot(
  ledger: storage.Storage,
  session: String,
) -> Result(Snapshot, String) {
  use _ <- result.try(permitted(ledger, "snapshot", session))
  storage.read(
    ledger,
    snapshot_sql,
    [sqlight.text(session), sqlight.text(session)],
    snapshot_decoder(session),
  )
  |> result.try(fn(rows) {
    list.first(rows)
    |> result.replace_error("could not capture history boundary")
  })
}

/// `snapshot` on a connection the caller already holds.
/// Only core calls this: it reads through a raw connection, which no
/// capability check covers, so the `albedo_extension_raw_store` lint
/// refuses it in extension code.
pub fn snapshot_in(
  db: sqlight.Connection,
  session: String,
) -> Result(Snapshot, String) {
  store.one(
    db,
    snapshot_sql,
    [sqlight.text(session), sqlight.text(session)],
    snapshot_decoder(session),
    "could not capture history boundary",
  )
}

/// Measure user and image-fit rows through the captured boundary.
/// `covered` is the last covered sequence. Return the newest covered user
/// sequence, whether any row remains uncovered, and the count of uncovered
/// user rows.
pub fn source_stats(
  ledger: storage.Storage,
  snapshot: Snapshot,
  covered: Int,
) -> Result(SourceStats, String) {
  use _ <- result.try(permitted(ledger, "source_stats", snapshot.session))
  storage.snapshot(ledger, fn(db) {
    use latest <- result.try(store.one(
      db,
      "SELECT MAX(seq) FROM transcript WHERE session=? AND seq<=? AND row_class IN ('user','image_fit')",
      [
        sqlight.text(snapshot.session),
        sqlight.int(int.min(covered, snapshot.upper)),
      ],
      decode.field(0, decode.optional(decode.int), decode.success),
      "transcript user boundary",
    ))
    use count <- result.try(store.one(
      db,
      "SELECT COUNT(*) FROM transcript WHERE session=? AND seq>? AND seq<=? AND row_class IN ('user','image_fit')",
      [
        sqlight.text(snapshot.session),
        sqlight.int(covered),
        sqlight.int(snapshot.upper),
      ],
      decode.field(0, decode.int, decode.success),
      "transcript user count",
    ))
    use uncovered <- result.try(store.one(
      db,
      "SELECT EXISTS(SELECT 1 FROM transcript WHERE session=? AND seq>? AND seq<=?)",
      [
        sqlight.text(snapshot.session),
        sqlight.int(covered),
        sqlight.int(snapshot.upper),
      ],
      decode.field(0, decode.int, decode.success),
      "transcript uncovered rows",
    ))
    Ok(SourceStats(latest, uncovered == 1, count))
  })
}

/// Find the `nth` user or image-fit row counting backward from the snapshot.
/// Pass 1 for the newest. Return `None` when there are fewer rows. User rows
/// are counted as `source_stats` counts them.
pub fn latest_user_seq(
  ledger: storage.Storage,
  snapshot: Snapshot,
  nth: Int,
) -> Result(Option(Int), String) {
  use _ <- result.try(permitted(ledger, "latest_user_seq", snapshot.session))
  storage.read(
    ledger,
    "SELECT seq FROM transcript WHERE session=? AND seq<=? AND row_class IN ('user','image_fit') ORDER BY seq DESC LIMIT 1 OFFSET ?",
    [
      sqlight.text(snapshot.session),
      sqlight.int(snapshot.upper),
      sqlight.int(nth - 1),
    ],
    decode.field(0, decode.int, decode.success),
  )
  |> result.map(fn(rows) { list.first(rows) |> option.from_result })
}

/// Return the first and last transcript sequences strictly before `seq`,
/// or `None` when empty. This uses the snapshot's session ID but does not clamp
/// `seq` to its upper bound; the caller must choose a boundary within the snapshot.
pub fn rows_before(
  ledger: storage.Storage,
  snapshot: Snapshot,
  seq: Int,
) -> Result(Option(#(Int, Int)), String) {
  use _ <- result.try(permitted(ledger, "rows_before", snapshot.session))
  storage.read(
    ledger,
    "SELECT MIN(seq),MAX(seq) FROM transcript WHERE session=? AND seq<?",
    [sqlight.text(snapshot.session), sqlight.int(seq)],
    {
      use first <- decode.field(0, decode.optional(decode.int))
      use last <- decode.field(1, decode.optional(decode.int))
      decode.success(case first, last {
        Some(first), Some(last) -> Some(#(first, last))
        _, _ -> None
      })
    },
  )
  |> result.map(fn(rows) {
    list.first(rows) |> option.from_result |> option.flatten
  })
}

/// The sequences of `session`'s first `limit` transcript rows after
/// `after`, in order. A caller that pages rows reads their identities here
/// and bounds its next `fold_sources` by the last one.
pub fn seqs(
  ledger: storage.Storage,
  session: String,
  after: Int,
  limit: Int,
) -> Result(List(Int), String) {
  use _ <- result.try(permitted(ledger, "seqs", session))
  storage.read(
    ledger,
    "SELECT seq FROM transcript WHERE session=? AND seq>? ORDER BY seq LIMIT ?",
    [sqlight.text(session), sqlight.int(after), sqlight.int(limit)],
    decode.field(0, decode.int, decode.success),
  )
}

/// When each of `ranges` of `session`'s transcript was written, in one read
/// snapshot: for a range `#(first, last)` of sequences, the timestamp of
/// the first row at or after `first` and of the last row at or before
/// `last`, in Unix milliseconds. A range without both is `None`. The
/// answers follow the order of `ranges`.
pub fn spans(
  ledger: storage.Storage,
  session: String,
  ranges: List(#(Int, Int)),
) -> Result(List(Option(#(Int, Int))), String) {
  use _ <- result.try(permitted(ledger, "spans", session))
  storage.snapshot(ledger, fn(db) {
    list.try_map(ranges, fn(range) {
      store.rows(
        db,
        "SELECT (SELECT timestamp FROM transcript WHERE session=?1 AND seq>=?2 ORDER BY seq LIMIT 1),(SELECT timestamp FROM transcript WHERE session=?1 AND seq<=?3 ORDER BY seq DESC LIMIT 1)",
        [sqlight.text(session), sqlight.int(range.0), sqlight.int(range.1)],
        {
          use first <- decode.field(0, decode.optional(decode.int))
          use last <- decode.field(1, decode.optional(decode.int))
          decode.success(#(first, last))
        },
      )
      |> result.map(fn(rows) {
        case rows {
          [#(Some(first), Some(last))] -> Some(#(first, last))
          _ -> None
        }
      })
    })
  })
}

/// Whether a person pinned `session`, and how many prompt tokens its latest
/// request used, when it recorded any.
pub type ContextUse {
  ContextUse(pinned: Bool, prompt_tokens: Option(Int))
}

/// `session`'s pin and context use, or `None` when it has no row.
pub fn context_use(
  ledger: storage.Storage,
  session: String,
) -> Result(Option(ContextUse), String) {
  use _ <- result.try(permitted(ledger, "context_use", session))
  storage.read(
    ledger,
    "SELECT pinned,usage_prompt_tokens FROM sessions WHERE id=?",
    [sqlight.text(session)],
    {
      use pinned <- decode.field(0, decode.optional(decode.int))
      use tokens <- decode.field(1, decode.optional(decode.int))
      decode.success(ContextUse(pinned == Some(1), tokens))
    },
  )
  |> result.map(fn(rows) { list.first(rows) |> option.from_result })
}

type FitSchedule =
  List(#(Int, image_fit.Replacements))

/// Fold chronologically inside the captured boundary. Stop avoids the next page;
/// image fits up to that boundary still apply to the selected earlier rows.
pub fn fold_sources(
  ledger: storage.Storage,
  snapshot: Snapshot,
  first: Int,
  last: Int,
  acc: a,
  step: fn(a, transcript.SourcedEntry) -> FoldStep(a),
) -> Result(a, String) {
  use _ <- result.try(permitted(ledger, "fold_sources", snapshot.session))
  use <- bool.guard(first > int.min(last, snapshot.upper), Ok(acc))
  let read = images.reader(ledger)
  use fits <- result.try(
    storage.read(
      ledger,
      "SELECT seq,payload FROM transcript WHERE session=? AND seq>=? AND seq<=? AND row_class='image_fit' ORDER BY seq DESC",
      [
        sqlight.text(snapshot.session),
        sqlight.int(first),
        sqlight.int(snapshot.upper),
      ],
      {
        use seq <- decode.field(0, decode.int)
        use payload <- decode.field(1, decode.bit_array)
        decode.success(#(seq, payload))
      },
    ),
  )
  use #(schedule, replacements) <- result.try(
    list.try_fold(fits, #([], image_fit.replacements()), fn(acc, row) {
      use fit <- result.try(
        transcript_codec.unpack_fit(row.1, read)
        |> result.replace_error("corrupt image fit row"),
      )
      let replacements = image_fit.add(acc.1, fit)
      Ok(#([#(row.0, acc.1), ..acc.0], replacements))
    }),
  )
  fold_source_pages(
    ledger,
    snapshot,
    first - 1,
    int.min(last, snapshot.upper),
    acc,
    step,
    schedule,
    replacements,
  )
}

fn fold_source_pages(
  ledger: storage.Storage,
  snapshot: Snapshot,
  after: Int,
  upper: Int,
  acc: a,
  step: fn(a, transcript.SourcedEntry) -> FoldStep(a),
  schedule: FitSchedule,
  replacements: image_fit.Replacements,
) -> Result(a, String) {
  use rows <- result.try(
    storage.snapshot(ledger, fn(db) {
      let read = fn(hash) { images.read(db, hash) }
      use rows <- result.try(store.rows(
        db,
        "SELECT seq,payload,timestamp,provider,thought_ms,phase,stamped FROM transcript WHERE session=? AND seq>? AND seq<=? ORDER BY seq LIMIT 128",
        [sqlight.text(snapshot.session), sqlight.int(after), sqlight.int(upper)],
        transcript_codec.source_row(),
      ))
      list.try_map(rows, transcript_codec.sourced_entry(
        snapshot.session,
        _,
        read,
      ))
    }),
  )
  case list.reverse(rows) {
    [] -> Ok(acc)
    [last, ..] ->
      case fold_source_rows(rows, acc, step, schedule, replacements) {
        Stop(#(acc, _, _)) -> Ok(acc)
        Continue(#(acc, schedule, replacements)) -> {
          fold_source_pages(
            ledger,
            snapshot,
            last.source.seq,
            upper,
            acc,
            step,
            schedule,
            replacements,
          )
        }
      }
  }
}

fn fold_source_rows(
  rows: List(transcript.SourcedEntry),
  acc: a,
  step: fn(a, transcript.SourcedEntry) -> FoldStep(a),
  schedule: FitSchedule,
  replacements: image_fit.Replacements,
) -> FoldStep(#(a, FitSchedule, image_fit.Replacements)) {
  case rows {
    [] -> Continue(#(acc, schedule, replacements))
    [row, ..rest] -> {
      let #(schedule, replacements) =
        advance_fits(schedule, replacements, row.source.seq)
      let entry = row.entry
      let row =
        transcript.SourcedEntry(
          ..row,
          entry: transcript.Entry(
            ..entry,
            input: image_fit.apply_replacements(entry.input, replacements),
          ),
        )
      case step(acc, row) {
        Stop(acc) -> Stop(#(acc, schedule, replacements))
        Continue(acc) ->
          fold_source_rows(rest, acc, step, schedule, replacements)
      }
    }
  }
}

fn advance_fits(
  schedule: FitSchedule,
  replacements: image_fit.Replacements,
  seq: Int,
) -> #(FitSchedule, image_fit.Replacements) {
  case schedule {
    [#(at, next), ..rest] if at <= seq -> advance_fits(rest, next, seq)
    _ -> #(schedule, replacements)
  }
}

/// Decode a stored transcript payload with lazy image payload reads.
/// Do not call inside a store callback.
pub fn read_input(
  ledger: storage.Storage,
  payload: BitArray,
) -> Result(types.Input, Nil) {
  transcript_codec.unpack(payload, images.reader(ledger))
}

/// Rows per page of the uploaded image search.
const upload_page_rows = 64

/// Read one bounded page of original user uploads; ImageBefore resumes the scan.
/// With no position, find the newest user row that contains images; later
/// image-fit rows do not replace the original bytes. Payload readers run after
/// the row snapshot has closed.
pub fn uploaded_image(
  ledger: storage.Storage,
  session: String,
  position: Option(Int),
  index: Int,
  before: Int,
) -> Result(UploadedImage, String) {
  use _ <- result.try(permitted(ledger, "uploaded_image", session))
  use <- bool.guard(index < 0, Error("image index must be nonnegative"))
  case position {
    None -> latest_uploaded_images(ledger, session, before, index)
    Some(position) -> {
      use rows <- result.try(storage.read(
        ledger,
        "SELECT payload FROM transcript WHERE session=? AND seq=? AND row_class='user'",
        [sqlight.text(session), sqlight.int(position)],
        decode.field(0, decode.bit_array, decode.success),
      ))
      use payload <- result.try(
        list.first(rows) |> result.replace_error("uploaded image not found"),
      )
      use uploaded <- result.try(
        user_images(ledger, payload)
        |> result.replace_error("uploaded image not found"),
      )
      uploaded_image_at(uploaded, index)
    }
  }
}

fn uploaded_image_at(
  uploaded: List(types.Image),
  index: Int,
) -> Result(UploadedImage, String) {
  uploaded
  |> list.drop(index)
  |> list.first
  |> result.map(ImageFound)
  |> result.replace_error("uploaded image not found")
}

// Bound each host call to one page. Python resumes the search between awaits,
// so cancelling its cell cannot leave an unbounded host worker scanning history.
fn latest_uploaded_images(
  ledger: storage.Storage,
  session: String,
  before: Int,
  index: Int,
) -> Result(UploadedImage, String) {
  let #(bound, arguments) = case before {
    0 -> #("", [sqlight.text(session)])
    _ -> #(" AND seq<?", [sqlight.text(session), sqlight.int(before)])
  }
  // The tag only selects candidates: prose can contain it, and legacy uploads
  // can still have inline bytes. Decode each candidate before accepting it.
  use rows <- result.try(storage.read(
    ledger,
    "SELECT seq FROM transcript WHERE session=? AND row_class='user' AND instr(payload,CAST('user_image' AS BLOB))>0"
      <> bound
      <> " ORDER BY seq DESC LIMIT ?",
    list.append(arguments, [sqlight.int(upload_page_rows)]),
    decode.field(0, decode.int, decode.success),
  ))
  let full = list.length(rows) == upload_page_rows
  use uploaded <- result.try(uploaded_images_in(ledger, session, rows))
  case uploaded {
    Some(images) -> uploaded_image_at(images, index)
    None ->
      case list.last(rows) {
        Ok(seq) if full -> Ok(ImageBefore(seq))
        _ -> Error("uploaded image not found")
      }
  }
}

// Only row identities are paged. One payload at a time is loaded and decoded,
// rather than retaining a page of potentially large user messages.
fn uploaded_images_in(
  ledger: storage.Storage,
  session: String,
  positions: List(Int),
) -> Result(Option(List(types.Image)), String) {
  case positions {
    [] -> Ok(None)
    [position, ..rest] -> {
      use rows <- result.try(storage.read(
        ledger,
        "SELECT payload FROM transcript WHERE session=? AND seq=? AND row_class='user'",
        [sqlight.text(session), sqlight.int(position)],
        decode.field(0, decode.bit_array, decode.success),
      ))
      case list.first(rows) |> result.try(user_images(ledger, _)) {
        Ok(images) -> Ok(Some(images))
        Error(_) -> uploaded_images_in(ledger, session, rest)
      }
    }
  }
}

fn user_images(
  ledger: storage.Storage,
  payload: BitArray,
) -> Result(List(types.Image), Nil) {
  use input <- result.try(read_input(ledger, payload))
  case input {
    types.UserImage(_, [_, ..] as images) -> Ok(images)
    _ -> Error(Nil)
  }
}

/// `storage.permit_session` for this module's `function`, which reads
/// `session`'s stored history (`capability.session_functions`).
fn permitted(
  ledger: storage.Storage,
  function: String,
  session: String,
) -> Result(Nil, String) {
  storage.permit_session(
    ledger,
    "albedo/harness/sdk/history",
    function,
    session,
  )
}
