//// Durable prefix forks and rewinds. These operations never start a session
//// actor; a rewind runs inside the actor of the session it cuts.

import albedo/harness/sdk/session_info

import albedo/daemon/conversation
import albedo/daemon/images
import albedo/daemon/operations
import albedo/daemon/refusal.{type Refusal}
import albedo/daemon/session_configuration
import albedo/daemon/shell_commands
import albedo/daemon/usage
import albedo/harness/sdk/follow
import albedo/harness/sdk/history as stored_history
import albedo/harness/sdk/message_content as events
import albedo/harness/sdk/store
import albedo/harness/sdk/transcript
import albedo/harness/sdk/transcript_codec
import albedo/openai_api/types
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

const incomplete_tool_result = "not executed after branch checkpoint"

type Row {
  Row(
    seq: Int,
    input: types.Input,
    timestamp: Option(Int),
    kind: Option(transcript.Kind),
  )
}

/// Create a durable, idle session containing exactly the selected prefix plus
/// protocol-completing results for tool calls interrupted by the checkpoint.
/// Runtime, Python, request-strategy, and usage state are intentionally absent.
pub type ForkCreation {
  ForkCreation(
    source_id: String,
    branch_id: String,
    checkpoint: Int,
    creation: conversation.Creation,
    tail: List(types.Input),
  )
}

pub fn fork_identified(
  ledger: store.Store,
  followers: List(follow.Follower),
  request: ForkCreation,
) -> Result(operations.Receipt, Refusal) {
  store.query(ledger, fn(db) {
    store.transaction_with(db, refusal.Unavailable, fn() {
      use _ <- result.try(conversation.creation_available_in(
        db,
        request.branch_id,
      ))
      operations.admit_in(
        db,
        request.creation.request,
        201,
        request.creation.submitted,
        None,
        fn(db) {
          use info <- result.try(fork_in(
            db,
            followers,
            request.source_id,
            request.branch_id,
            request.checkpoint,
          ))
          use _ <- result.try(
            list.try_each(request.tail, fn(input) {
              append_input(
                db,
                request.branch_id,
                info.provider,
                input,
                Some(transcript.Said(None)),
              )
            })
            |> refusal.storage,
          )
          use info <- result.try(
            case
              conversation.latest_user(
                list.map(request.tail, fn(input) {
                  #(input, Some(transcript.Said(None)))
                }),
              )
            {
              None -> Ok(info)
              Some(text) -> {
                let title = conversation.title(text)
                use _ <- result.map(
                  store.run(db, "UPDATE sessions SET title=? WHERE id=?", [
                    sqlight.text(title),
                    sqlight.text(request.branch_id),
                  ]),
                )
                session_info.Info(..info, title: title)
              }
            }
            |> refusal.storage,
          )
          conversation.record_creation_in(
            db,
            request.branch_id,
            conversation.Creation(
              ..request.creation,
              resolved: conversation.resolved_creation(info),
            ),
          )
          |> refusal.storage
        },
      )
    })
  })
}

pub fn fork(
  ledger: store.Store,
  followers: List(follow.Follower),
  source_id: String,
  branch_id: String,
  checkpoint: Int,
) -> Result(conversation.Info, String) {
  store.query(ledger, fn(db) {
    store.transaction_with(db, refusal.Unavailable, fn() {
      fork_in(db, followers, source_id, branch_id, checkpoint)
    })
  })
  |> result.map_error(refusal.explain)
}

/// Every declared extension's `follow.Forked` runs right after the prefix is
/// copied, before the selection and completing results are added.
fn fork_in(
  db: sqlight.Connection,
  followers: List(follow.Follower),
  source_id: String,
  branch_id: String,
  checkpoint: Int,
) -> Result(conversation.Info, Refusal) {
  use _ <- result.try(
    case
      source_id != branch_id
      && checkpoint > 0
      && string.byte_size(branch_id) > 0
      && string.byte_size(branch_id) <= 200
    {
      True -> Ok(Nil)
      False -> Error(refusal.BranchInvalid)
    },
  )
  use source <- result.try(
    stored_history.read_info(db, source_id) |> refusal.storage,
  )
  use desired <- result.try(
    session_configuration.read_in(db, source_id) |> refusal.storage,
  )
  let source = session_info.Info(..source, cwd: desired.workspace)
  use rows <- result.try(
    read_prefix(db, source_id, checkpoint) |> refusal.storage,
  )
  use _ <- result.try(case list.last(rows) {
    Ok(row) if row.seq == checkpoint -> Ok(Nil)
    _ -> Error(refusal.CheckpointNotFound)
  })
  use pending <- result.try(unmatched_calls(rows))
  let title = prefix_title(rows)
  use _ <- result.try(
    insert_session(db, source, branch_id, title) |> refusal.storage,
  )
  use copies <- result.try(
    copy_prefix(db, source_id, branch_id, checkpoint, rows)
    |> refusal.storage,
  )
  use _ <- result.try(
    follow.apply(
      followers,
      db,
      follow.Forked(
        source_id,
        branch_id,
        checkpoint,
        list.map(rows, fn(row) { row.seq }),
        copies,
      ),
    )
    |> refusal.storage,
  )
  use _ <- result.try(
    copy_selection(db, source_id, branch_id) |> refusal.storage,
  )
  use _ <- result.try(
    append_incomplete_results(db, branch_id, source.provider, pending)
    |> refusal.storage,
  )
  Ok(session_info.Info(
    branch_id,
    title,
    source.cwd,
    source.provider,
    source.model,
    source.protocol,
    session_info.Idle,
    None,
    source.effort,
    source.fast,
    source.cyber_access,
  ))
}

/// What a rewind leaves: the archived copy of the whole session, and the text
/// of the user message it cut at when a person wrote it.
pub type Rewound {
  Rewound(archive_id: String, input: Option(String))
}

/// Cut `session_id` back to the rows before the user message at `checkpoint`.
/// The whole session is copied first into `archive_id`, an archived session of
/// its own, so nothing is lost; what derives from the removed rows goes with
/// them. A `summary` of the removed rows is added after the cut as a note from
/// origin `rewind`; `expected_last` is the last row it covered, and the rewind
/// is refused when the session has grown past it since.
pub fn rewind(
  ledger: store.Store,
  followers: List(follow.Follower),
  session_id: String,
  archive_id: String,
  checkpoint: Int,
  summary: Option(String),
  expected_last: Option(Int),
) -> Result(Rewound, Refusal) {
  store.query(ledger, fn(db) {
    store.transaction_with(db, refusal.Unavailable, fn() {
      rewind_in(
        db,
        followers,
        session_id,
        archive_id,
        checkpoint,
        summary,
        expected_last,
      )
    })
  })
}

fn rewind_in(
  db: sqlight.Connection,
  followers: List(follow.Follower),
  id: String,
  archive_id: String,
  checkpoint: Int,
  summary: Option(String),
  expected_last: Option(Int),
) -> Result(Rewound, Refusal) {
  use cut <- result.try(read_cut(db, id, checkpoint))
  use last <- result.try(
    store.one(
      db,
      "SELECT MAX(seq) FROM transcript WHERE session=?",
      [sqlight.text(id)],
      decode.field(0, decode.int, decode.success),
      "session has no history",
    )
    |> refusal.storage,
  )
  use _ <- result.try(case expected_last {
    Some(seen) if seen != last -> Error(refusal.HistoryChanged)
    _ -> Ok(Nil)
  })
  use source <- result.try(stored_history.read_info(db, id) |> refusal.storage)
  use _ <- result.try(fork_in(db, followers, id, archive_id, last))
  use _ <- result.try(
    store.run(db, "UPDATE sessions SET archived=1,title=? WHERE id=?", [
      sqlight.text(conversation.title("rewound: " <> source.title)),
      sqlight.text(archive_id),
    ])
    |> refusal.storage,
  )
  use kept <- result.try(read_prefix(db, id, checkpoint - 1) |> refusal.storage)
  use pending <- result.try(unmatched_calls(kept))
  use tail <- result.try(read_tail(db, id, checkpoint) |> refusal.storage)
  use hashes <- result.try(images.session_hashes(db, id) |> refusal.storage)
  let through = case list.last(kept) {
    Ok(row) -> row.seq
    Error(_) -> 0
  }
  use _ <- result.try(
    remove_tail(db, followers, id, checkpoint, through, tail) |> refusal.storage,
  )
  use _ <- result.try(
    conversation.reset_preview_in(
      db,
      id,
      conversation.latest_user(
        list.map(kept, fn(row) { #(row.input, row.kind) }),
      ),
      through,
    )
    |> refusal.storage,
  )
  use _ <- result.try(
    append_incomplete_results(db, id, source.provider, pending)
    |> refusal.storage,
  )
  use _ <- result.try(
    case summary {
      Some(text) ->
        append_note(db, id, source.provider, "rewind", rewind_note(text))
      None -> Ok(Nil)
    }
    |> refusal.storage,
  )
  use _ <- result.try(images.release(db, hashes) |> refusal.storage)
  Ok(Rewound(archive_id, conversation.latest_user([#(cut.input, cut.kind)])))
}

/// What the model is told after a rewind that kept a summary.
fn rewind_note(summary: String) -> String {
  "The conversation was rewound to before a message, and what followed it was removed. Files and other state on disk were not rolled back. Summary of the removed part:\n\n"
  <> summary
}

/// The user row a rewind cuts before.
fn read_cut(
  db: sqlight.Connection,
  id: String,
  checkpoint: Int,
) -> Result(Row, Refusal) {
  use rows <- result.try(
    store.rows(
      db,
      "SELECT seq,payload,timestamp,row_kind FROM transcript WHERE session=? AND seq=? AND row_class='user'",
      [sqlight.text(id), sqlight.int(checkpoint)],
      row_decoder(),
    )
    |> refusal.storage,
  )
  case rows {
    [row] -> decode_row(row) |> refusal.storage
    _ -> Error(refusal.CheckpointNotFound)
  }
}

fn read_tail(
  db: sqlight.Connection,
  id: String,
  from: Int,
) -> Result(List(Row), String) {
  use rows <- result.try(store.rows(
    db,
    "SELECT seq,payload,timestamp,row_kind FROM transcript WHERE session=? AND seq>=? ORDER BY seq",
    [sqlight.text(id), sqlight.int(from)],
    row_decoder(),
  ))
  list.try_map(rows, decode_row)
}

/// Delete the rows from `cut` on and everything indexed by their positions.
/// Markers follow the rule a fork applies: one anchored at the last row kept
/// belongs to the input after it, which is gone. Provider request records stay
/// for usage and lose the link to a row that no longer exists. Notes, rolling
/// state and archives check their own fingerprint against the history, so a
/// cut they covered is recomputed rather than trusted. Every declared
/// extension that indexes rows by position, quarantined ones included, drops
/// them through `follow.Truncated`.
fn remove_tail(
  db: sqlight.Connection,
  followers: List(follow.Follower),
  id: String,
  cut: Int,
  through: Int,
  tail: List(Row),
) -> Result(Nil, String) {
  use _ <- result.try(
    list.filter_map(tail, fn(row) { cell_id(row.input) })
    |> list.try_each(fn(cell_id) {
      store.run(
        db,
        "DELETE FROM transcript_traces WHERE session=? AND cell_id=?",
        [sqlight.text(id), sqlight.text(cell_id)],
      )
    }),
  )
  use _ <- result.try(
    list.try_each(
      [
        "UPDATE shell_commands SET history_seq=0,delivery='detached' WHERE session=? AND history_seq>=?",
        "DELETE FROM session_side_questions WHERE session=? AND checkpoint>=?",
        "DELETE FROM transcript_calls WHERE session=? AND seq>=?",
        "DELETE FROM transcript_quarantine WHERE session=? AND seq>=?",
        "DELETE FROM submission_events WHERE session=? AND seq>=?",
        "UPDATE provider_requests SET seq=NULL WHERE session=? AND seq>=?",
        "DELETE FROM transcript WHERE session=? AND seq>=?",
      ],
      fn(sql) { store.run(db, sql, [sqlight.text(id), sqlight.int(cut)]) },
    ),
  )
  use _ <- result.try(
    store.run(
      db,
      "DELETE FROM continuation_markers WHERE session=? AND seq>=?",
      [sqlight.text(id), sqlight.int(through)],
    ),
  )
  follow.apply(followers, db, follow.Truncated(id, through))
}

fn row_decoder() -> decode.Decoder(
  #(Int, BitArray, Option(Int), Option(transcript.Kind)),
) {
  use seq <- decode.field(0, decode.int)
  use payload <- decode.field(1, decode.bit_array)
  use timestamp <- decode.field(2, decode.optional(decode.int))
  use kind <- decode.field(3, conversation.saved_kind())
  decode.success(#(seq, payload, timestamp, kind))
}

fn decode_row(
  row: #(Int, BitArray, Option(Int), Option(transcript.Kind)),
) -> Result(Row, String) {
  let #(seq, payload, timestamp, kind) = row
  use input <- result.try(
    transcript_codec.unpack(payload, unread)
    |> result.replace_error("invalid saved transcript item"),
  )
  Ok(Row(seq, input, timestamp, kind))
}

fn read_prefix(
  db: sqlight.Connection,
  id: String,
  checkpoint: Int,
) -> Result(List(Row), String) {
  use rows <- result.try(store.rows(
    db,
    "SELECT seq,payload,timestamp,row_kind FROM transcript WHERE session=? AND seq<=? ORDER BY seq",
    [sqlight.text(id), sqlight.int(checkpoint)],
    row_decoder(),
  ))
  list.try_map(rows, decode_row)
}

fn prefix_title(rows: List(Row)) -> String {
  rows
  |> list.map(fn(row) { #(row.input, row.kind) })
  |> conversation.latest_user
  |> conversation.title_or_default
}

fn unmatched_calls(rows: List(Row)) -> Result(List(String), Refusal) {
  list.try_fold(rows, [], fn(pending, row) {
    case row.input {
      types.Replay(_) ->
        list.try_fold(events.calls(row.input), pending, fn(pending, call) {
          case list.contains(pending, call.id) {
            True ->
              Error(refusal.CheckpointIncomplete(
                "duplicate tool call id before checkpoint",
              ))
            False -> Ok(list.append(pending, [call.id]))
          }
        })
      types.ToolOutput(id, _, _) ->
        case list.contains(pending, id) {
          True -> Ok(list.filter(pending, fn(value) { value != id }))
          False ->
            Error(refusal.CheckpointIncomplete(
              "checkpoint contains a tool result without its call",
            ))
        }
      _ -> Ok(pending)
    }
  })
}

fn insert_session(
  db: sqlight.Connection,
  source: conversation.Info,
  id: String,
  title: String,
) -> Result(Nil, String) {
  store.run(
    db,
    "INSERT INTO sessions(id,title,cwd,provider,model,protocol,effort,fast,cyber_access,stage,activity_seq,last_assistant_at,created_at,activity_at) SELECT ?,?,?,?,?,?,?,?,?,'idle',COALESCE(MAX(activity_seq),0)+1,NULL,?,? FROM sessions",
    [
      sqlight.text(id),
      sqlight.text(title),
      sqlight.text(source.cwd),
      sqlight.text(source.provider),
      sqlight.text(source.model),
      sqlight.text(conversation.protocol(source.protocol)),
      sqlight.nullable(sqlight.text, source.effort),
      sqlight.int(case source.fast {
        True -> 1
        False -> 0
      }),
      sqlight.nullable(sqlight.text, source.cyber_access),
      sqlight.int(usage.now()),
      sqlight.int(usage.now()),
    ],
  )
}

fn copy_prefix(
  db: sqlight.Connection,
  source_id: String,
  branch_id: String,
  checkpoint: Int,
  rows: List(Row),
) -> Result(List(Int), String) {
  use _ <- result.try(store.run(
    db,
    // A branch starts with no rename notes, so the rows it copies carry the
    // profile they belong to now (conversation.renamed in SQL).
    "INSERT INTO transcript(session,payload,timestamp,provider,thought_ms,row_class,turn_id,phase,row_kind,stamped) SELECT ?,payload,timestamp,COALESCE((SELECT r.to_name FROM session_profile_renames r WHERE r.session=t.session AND r.from_name=t.provider AND t.seq<=r.through_seq ORDER BY r.through_seq LIMIT 1),provider),thought_ms,row_class,turn_id,phase,row_kind,stamped FROM transcript t WHERE session=? AND seq<=? ORDER BY seq",
    [
      sqlight.text(branch_id),
      sqlight.text(source_id),
      sqlight.int(checkpoint),
    ],
  ))
  use positions <- result.try(store.rows(
    db,
    "SELECT seq FROM transcript WHERE session=? ORDER BY seq",
    [sqlight.text(branch_id)],
    decode.field(0, decode.int, decode.success),
  ))
  list.try_each(list.zip(rows, positions), fn(pair) {
    use _ <- result.try(conversation.index_entry_in(
      db,
      branch_id,
      pair.1,
      pair.0.input,
      pair.0.kind,
    ))
    use _ <- result.try(shell_commands.copy_in(
      db,
      source_id,
      branch_id,
      pair.0.seq,
      pair.1,
    ))
    use _ <- result.try(copy_input_metadata(
      db,
      source_id,
      branch_id,
      #(pair.0.seq, pair.1),
      checkpoint,
    ))
    case cell_id(pair.0.input) {
      Error(_) -> Ok(Nil)
      Ok(cell_id) -> {
        use traces <- result.try(
          conversation.traces_in(db, source_id, [cell_id]),
        )
        list.try_each(traces, fn(trace) {
          store.run(
            db,
            "INSERT OR IGNORE INTO transcript_traces(session,cell_id,payload) VALUES(?,?,?)",
            [
              sqlight.text(branch_id),
              sqlight.text(trace.0),
              sqlight.text(json.to_string(trace.1)),
            ],
          )
        })
      }
    }
  })
  |> result.replace(positions)
}

/// The cell a tool result reports, when it is a cell's.
fn cell_id(input: types.Input) -> Result(String, Nil) {
  case input {
    types.ToolOutput(_, output, _) ->
      json.parse(output, decode.field("cell_id", decode.string, decode.success))
      |> result.replace_error(Nil)
    _ -> Error(Nil)
  }
}

fn copy_input_metadata(
  db: sqlight.Connection,
  source_id: String,
  branch_id: String,
  positions: #(Int, Int),
  checkpoint: Int,
) -> Result(Nil, String) {
  use _ <- result.try(
    store.run(
      db,
      "INSERT INTO submission_events(session,seq,operation_id,payload) SELECT ?,?,operation_id,payload FROM submission_events WHERE session=? AND seq=? ORDER BY rowid",
      [
        sqlight.text(branch_id),
        sqlight.int(positions.1),
        sqlight.text(source_id),
        sqlight.int(positions.0),
      ],
    ),
  )
  // A marker follows its anchor row. Markers at the checkpoint itself are
  // later inputs and do not belong to that inclusive transcript prefix.
  store.run(
    db,
    "INSERT INTO continuation_markers(operation_id,session,seq,payload,timestamp,turn_id) SELECT operation_id,?,?,payload,timestamp,turn_id FROM continuation_markers WHERE session=? AND seq=? AND seq<? ORDER BY rowid",
    [
      sqlight.text(branch_id),
      sqlight.int(positions.1),
      sqlight.text(source_id),
      sqlight.int(positions.0),
      sqlight.int(checkpoint),
    ],
  )
}

fn copy_selection(
  db: sqlight.Connection,
  source_id: String,
  branch_id: String,
) -> Result(Nil, String) {
  use _ <- result.try(
    store.run(
      db,
      "INSERT INTO session_selection(session,kind,candidate,preference_key,enabled) SELECT ?,kind,candidate,preference_key,enabled FROM session_selection WHERE session=?",
      [sqlight.text(branch_id), sqlight.text(source_id)],
    ),
  )
  store.run(
    db,
    "INSERT INTO session_extensions(session,name,enabled) SELECT ?,name,enabled FROM session_extensions WHERE session=?",
    [sqlight.text(branch_id), sqlight.text(source_id)],
  )
}

fn append_incomplete_results(
  db: sqlight.Connection,
  branch_id: String,
  provider: String,
  pending: List(String),
) -> Result(Nil, String) {
  list.try_each(pending, fn(call_id) {
    store.run(
      db,
      "INSERT INTO transcript(session,payload,timestamp,provider,row_class) VALUES(?,?,NULL,?,'other')",
      [
        sqlight.text(branch_id),
        sqlight.blob(
          transcript_codec.pack(
            types.ToolOutput(call_id, incomplete_tool_result, []),
          ),
        ),
        sqlight.text(provider),
      ],
    )
  })
}

/// A note from the daemon, stored as the user row the model reads.
fn append_note(
  db: sqlight.Connection,
  id: String,
  provider: String,
  origin: String,
  text: String,
) -> Result(Nil, String) {
  let note = transcript.note_row(origin, text)
  append_input(db, id, provider, note.0, Some(note.1))
}

fn append_input(
  db: sqlight.Connection,
  id: String,
  provider: String,
  input: types.Input,
  kind: Option(transcript.Kind),
) -> Result(Nil, String) {
  use position <- result.try(store.one(
    db,
    "INSERT INTO transcript(session,payload,timestamp,provider,row_class,phase,row_kind,stamped) VALUES(?,?,?,?,?,?,?,1) RETURNING seq",
    [
      sqlight.text(id),
      sqlight.blob(transcript_codec.pack(input)),
      sqlight.int(usage.now()),
      sqlight.text(provider),
      sqlight.text(transcript.row_class(input)),
      case input {
        types.Assistant(_) -> sqlight.text("final")
        _ -> sqlight.null()
      },
      sqlight.nullable(sqlight.text, option.map(kind, transcript.kind_json)),
    ],
    decode.field(0, decode.int, decode.success),
    "history input was not committed",
  ))
  conversation.index_entry_in(db, id, position, input, kind)
}

/// History rows are previews and fork bookkeeping (a fork copies payload bytes,
/// references included); none is sent to a model, so none reads an image.
fn unread(_hash: String) -> Result(String, Nil) {
  Error(Nil)
}
