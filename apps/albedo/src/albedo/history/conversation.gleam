import albedo/commands/shell_commands
import albedo/history/tool_results
import albedo/kernel/cell_storage
import albedo/kernel/journal
import albedo/refusal.{type Refusal}
import albedo/session/family
import albedo/session/session_configuration
import albedo/session/session_lookup
import albedo/session/session_workspace
import albedo/storage/images
import albedo/storage/mail
import albedo/storage/migrations/conversation_columns
import albedo/storage/operations
import albedo/storage/requests
import albedo/storage/session_rows
import albedo/storage/transcript_rows
import albedo/usage/cache_fade
import albedo/usage/usage
import albedo/usage/usage_hours
import albedo_bytes/scalars
import albedo_model as types
import albedo_model/cost
import albedo_sdk/context_block
import albedo_sdk/history
import albedo_sdk/image_fit
import albedo_sdk/images as image_store
import albedo_sdk/letter as mail_value
import albedo_sdk/message_content as events
import albedo_sdk/session_identity as identity
import albedo_sdk/session_info.{Importing, Info, Interrupted, Model, Tool}
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transcript.{type FoldStep, Continue, Stop}
import albedo_sdk/transcript_codec.{type SourceRow} as codec
import gleam/bool
import gleam/dynamic/decode
import gleam/int
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import gleam/string
import sqlight

pub type Info =
  session_info.Info

pub type RunCompletion {
  RunCompletion(
    session_id: String,
    run_id: String,
    stage: Stage,
    state: operations.TurnState,
  )
}

pub type Preview {
  Preview(text: String, transcript_count: Int, truncated: Bool)
}

pub type CapturedInfo {
  CapturedInfo(
    info: Info,
    pending_inputs: List(operations.Pending),
    input_order: Int,
    history_high_water: Int,
    created_at: Option(Int),
    activity_at: Option(Int),
    revision: Int,
    family: family.Facts,
    continuation_high_water: Int,
    automatic_name: String,
    configuration: session_configuration.Configuration,
    workspace_change: Option(session_workspace.Pending),
    preview: Preview,
    current_request: Option(mail.Request),
  )
}

/// Captures metadata and the transcript boundary in one read snapshot.
pub fn capture(
  ledger: store.Store,
  id: String,
) -> Result(CapturedInfo, Refusal) {
  store.snapshot(ledger, fn(db) { capture_in(db, id) })
}

/// Capture using the caller's connection so a collection shares one boundary.
pub fn capture_in(
  db: sqlight.Connection,
  id: String,
) -> Result(CapturedInfo, Refusal) {
  use info <- result.try(session_lookup.info_in(db, id))
  use metadata <- result.try(
    store.one(
      db,
      "SELECT input_order,COALESCE((SELECT MAX(seq) FROM transcript WHERE session=sessions.id),0),created_at,activity_at,config_revision,COALESCE((SELECT MAX(rowid) FROM continuation_markers WHERE session=sessions.id),0),preview_text,COALESCE(transcript_count,0),preview_truncated FROM sessions WHERE id=?",
      [sqlight.text(id)],
      {
        use order <- decode.field(0, decode.int)
        use high_water <- decode.field(1, decode.int)
        use created <- decode.field(2, decode.optional(decode.int))
        use activity <- decode.field(3, decode.optional(decode.int))
        use revision <- decode.field(4, decode.int)
        use continuation_high_water <- decode.field(5, decode.int)
        use preview_text <- decode.field(6, decode.string)
        use transcript_count <- decode.field(7, decode.int)
        use preview_truncated <- decode.field(8, sqlight.decode_bool())
        decode.success(#(
          order,
          high_water,
          created,
          activity,
          revision,
          continuation_high_water,
          Preview(preview_text, transcript_count, preview_truncated),
        ))
      },
      "session not found",
    )
    |> refusal.storage,
  )
  use pending <- result.try(operations.pending_in(db, id) |> refusal.storage)
  use configuration <- result.try(
    session_configuration.read_in(db, id) |> refusal.storage,
  )
  use workspace_change <- result.try(
    session_workspace.pending_in(db, id) |> refusal.storage,
  )
  use current_request <- result.try(
    mail.parent_request_in(db, id) |> refusal.storage,
  )
  Ok(CapturedInfo(
    info,
    pending,
    metadata.0,
    metadata.1,
    metadata.2,
    metadata.3,
    metadata.4,
    configuration.family,
    metadata.5,
    configuration.automatic_name,
    configuration,
    workspace_change,
    metadata.6,
    current_request,
  ))
}

/// The resolved configuration retained in an immutable creation receipt.
pub fn resolved_creation(info: Info) -> String {
  json.object([
    #("workspace", json.string(info.cwd)),
    #("provider_profile", json.string(info.provider)),
    #("model", json.string(info.model)),
    #("effort", json.nullable(info.effort, json.string)),
  ])
  |> json.to_string
}

pub type Creation {
  Creation(
    request: operations.Request,
    submitted: String,
    resolved: String,
    name: Option(String),
  )
}

pub type CreationRecord {
  CreationRecord(
    submitted: Option(String),
    resolved: Option(String),
    decided_at: Option(Int),
    deleted_at: Option(Int),
  )
}

pub type ChildCreation {
  ChildCreation(
    info: Info,
    creation: Creation,
    parent_id: String,
    name: String,
    input: operations.Request,
    payload: BitArray,
    task: mail_value.Letter,
  )
}

const creation_schema =
  "CREATE TABLE IF NOT EXISTS session_creation(session_id TEXT PRIMARY KEY,submitted TEXT,resolved TEXT,decided_at INTEGER,deleted_at INTEGER); CREATE INDEX IF NOT EXISTS session_creation_deleted ON session_creation(deleted_at) WHERE deleted_at IS NOT NULL;"

pub fn creation(
  ledger: store.Store,
  id: String,
) -> Result(Option(CreationRecord), String) {
  store.read(ledger, creation_query, [sqlight.text(id)], creation_decoder())
  |> result.map(fn(rows) { list.first(rows) |> option.from_result })
}

/// `creation` inside a query or snapshot the caller already holds.
pub fn creation_in(
  db: sqlight.Connection,
  id: String,
) -> Result(Option(CreationRecord), String) {
  store.rows(db, creation_query, [sqlight.text(id)], creation_decoder())
  |> result.map(fn(rows) { list.first(rows) |> option.from_result })
}

const creation_query =
  "SELECT submitted,resolved,decided_at,deleted_at FROM session_creation WHERE session_id=?"

fn creation_decoder() -> decode.Decoder(CreationRecord) {
  use submitted <- decode.field(0, decode.optional(decode.string))
  use resolved <- decode.field(1, decode.optional(decode.string))
  use decided_at <- decode.field(2, decode.optional(decode.int))
  use deleted_at <- decode.field(3, decode.optional(decode.int))
  decode.success(CreationRecord(submitted, resolved, decided_at, deleted_at))
}

pub fn prune_creation(ledger: store.Store) -> Result(Nil, String) {
  store.write(
    ledger,
    "DELETE FROM session_creation WHERE session_id IN (SELECT session_id FROM session_creation WHERE deleted_at IS NOT NULL AND deleted_at<? ORDER BY deleted_at LIMIT 128)",
    [sqlight.int(usage.now() - operations.retention_ms)],
  )
}

pub fn record_creation_in(
  db: sqlight.Connection,
  id: String,
  creation: Creation,
) -> Result(Nil, String) {
  use _ <- result.try(
    store.run(
      db,
      "INSERT INTO session_creation(session_id,submitted,resolved,decided_at) VALUES(?,?,?,?)",
      [
        sqlight.text(id),
        sqlight.text(creation.submitted),
        sqlight.text(creation.resolved),
        sqlight.int(usage.now()),
      ],
    ),
  )
  store.run(
    db,
    "UPDATE sessions SET name=?,config_revision=config_revision+1 WHERE id=?",
    [
      sqlight.nullable(
        sqlight.text,
        option.then(creation.name, session_configuration.clean_name),
      ),
      sqlight.text(id),
    ],
  )
}

pub fn create_identified(
  ledger: store.Store,
  info: Info,
  creation: Creation,
  context_window: Option(Int),
) -> Result(operations.Receipt, Refusal) {
  store.query(ledger, fn(db) {
    store.transaction_with(db, refusal.Unavailable, fn() {
      use _ <- result.try(creation_available_in(db, info.id))
      operations.admit_in(
        db,
        creation.request,
        201,
        creation.submitted,
        None,
        fn(db) {
          use _ <- result.try(refusal.storage(create_in(db, info)))
          use _ <- result.try(
            refusal.storage(session_configuration.save_context_window_in(
              db,
              info.id,
              context_window,
            )),
          )
          refusal.storage(record_creation_in(db, info.id, creation))
        },
      )
    })
  })
}

/// An ACP session: the durable marker and its overlay identities commit
/// with the session and its creation receipt.
pub fn create_acp_identified(
  ledger: store.Store,
  info: Info,
  creation: Creation,
  identities: String,
) -> Result(operations.Receipt, Refusal) {
  store.query(ledger, fn(db) {
    store.transaction_with(db, refusal.Unavailable, fn() {
      use _ <- result.try(creation_available_in(db, info.id))
      operations.admit_in(
        db,
        creation.request,
        201,
        creation.submitted,
        None,
        fn(db) {
          use _ <- result.try(refusal.storage(create_in(db, info)))
          use _ <- result.try(
            refusal.storage(
              store.run(
                db,
                "UPDATE sessions SET acp=1, acp_overlay_identities=? WHERE id=?",
                [sqlight.text(identities), sqlight.text(info.id)],
              ),
            ),
          )
          refusal.storage(record_creation_in(db, info.id, creation))
        },
      )
    })
  })
}

/// Record the overlay an ACP session now requires.
pub fn set_acp_identities(
  ledger: store.Store,
  id: String,
  identities: String,
) -> Result(Nil, String) {
  store.query(ledger, fn(db) {
    store.run(
      db,
      "UPDATE sessions SET acp_overlay_identities=? WHERE id=? AND acp=1",
      [sqlight.text(identities), sqlight.text(id)],
    )
  })
}

pub fn create_child_identified(
  ledger: store.Store,
  child: ChildCreation,
) -> Result(operations.Receipt, Refusal) {
  use limits <- result.try(refusal.storage(family.limits()))
  store.query(ledger, fn(db) {
    store.transaction_with(db, refusal.Unavailable, fn() {
      use _ <- result.try(creation_available_in(db, child.info.id))
      operations.admit_in(
        db,
        child.creation.request,
        201,
        child.creation.submitted,
        None,
        fn(db) {
          use above <- result.try(
            refusal.storage(session_configuration.read_in(db, child.parent_id)),
          )
          let info = Info(..child.info, cwd: above.workspace)
          let creation =
            Creation(..child.creation, resolved: resolved_creation(info))
          use _ <- result.try(
            case
              child.input.target == child.info.id
              && child.input.kind != operations.Create
              && child.task.id == child.input.id
              && child.task.recipient == child.info.id
              && child.task.sender == Some(child.parent_id)
              && child.task.kind == mail_value.Task
            {
              True -> Ok(Nil)
              False -> Error(refusal.Unavailable("invalid child task identity"))
            },
          )
          use _ <- result.try(case operations.check_in(db, child.input) {
            Ok(None) -> Ok(Nil)
            Ok(Some(_)) -> Error(refusal.InputConflict)
            Error(error) -> Error(error)
          })
          use _ <- result.try(refusal.storage(create_in(db, info)))
          use _ <- result.try(family.link_in(
            db,
            child.info.id,
            child.parent_id,
            child.name,
            limits,
          ))
          use _ <- result.try(
            refusal.storage(record_creation_in(db, child.info.id, creation)),
          )
          operations.admit_pending_in(
            db,
            child.input,
            fn(db) {
              case
                mail.put(
                  db,
                  child.task,
                  mail.Stored(
                    ..mail.stored(child.task.kind),
                    display: Some(mail.display(child.task)),
                    payload: Some(child.payload),
                  ),
                )
              {
                Ok(True) -> Ok(Nil)
                Ok(False) ->
                  Error(refusal.Unavailable("child task inbox is full"))
                Error(error) -> Error(refusal.Unavailable(error))
              }
            },
            202,
            "{}",
          )
          |> result.replace(Nil)
        },
      )
    })
  })
}

/// Creation preconditions apply before receipt recovery. A retained decision
/// describes the original creation; it cannot authorize replacing its resource.
pub fn creation_available_in(
  db: sqlight.Connection,
  id: String,
) -> Result(Nil, Refusal) {
  use #(exists, deleted) <- result.try(
    store.one(
      db,
      "SELECT EXISTS(SELECT 1 FROM sessions WHERE id=?),EXISTS(SELECT 1 FROM session_creation WHERE session_id=? AND deleted_at IS NOT NULL)",
      [sqlight.text(id), sqlight.text(id)],
      {
        use exists <- decode.field(0, decode.int)
        use deleted <- decode.field(1, decode.int)
        decode.success(#(exists == 1, deleted == 1))
      },
      "creation lookup failed",
    )
    |> refusal.storage,
  )
  case exists, deleted {
    True, _ -> Error(refusal.SessionExists)
    False, True -> Error(refusal.SessionDeleted)
    False, False -> Ok(Nil)
  }
}

/// Completion and receipt expiry start together. Transcript consumption alone
/// cannot retire an input whose worker is still running.
pub fn finish_turn(
  ledger: store.Store,
  completion: RunCompletion,
  record_answer: fn(sqlight.Connection) -> Result(Nil, String),
) -> Result(Int, String) {
  let now = usage.now()
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use _ <- result.try(operations.finish_turn_in(
        db,
        completion.run_id,
        completion.state,
        now,
      ))
      use _ <- result.try(record_answer(db))
      store.run(
        db,
        "UPDATE sessions SET stage=?,activity_at=?,activity_seq=(SELECT COALESCE(MAX(activity_seq),0)+1 FROM sessions) WHERE id=?",
        [
          sqlight.text(session_info.stage_name(completion.stage)),
          sqlight.int(now),
          sqlight.text(completion.session_id),
        ],
      )
      |> result.replace(now)
    })
  })
}

/// Where a session's turn stood at its last commit. A daemon restart resumes
/// a session left at `Model` or `Tool`; `Interrupted` is a turn that ended
/// cancelled or failed and is not resumed. `Importing` is a session a transfer
/// has inserted but not yet activated (`transfer/transfers`); it is not resumed.
pub type Stage =
  session_info.Stage

/// A restart picks up a turn that was waiting on the model or a tool.
pub fn resumable(stage: Stage) -> Bool {
  stage == Model || stage == Tool
}

pub fn initialise(store: store.Store) -> Result(Nil, String) {
  use _ <- result.try(
    store.query(store, fn(db) {
      store.transaction(db, fn() {
        use _ <- result.try(store.exec(
          db,
          "CREATE TABLE IF NOT EXISTS sessions(id TEXT PRIMARY KEY,title TEXT NOT NULL DEFAULT 'new session',cwd TEXT NOT NULL,model TEXT NOT NULL,protocol TEXT NOT NULL,stage TEXT NOT NULL DEFAULT 'idle',provider TEXT,fast INTEGER NOT NULL DEFAULT 0 CHECK(fast IN (0,1)),activity_seq INTEGER,last_assistant_at INTEGER,usage_model TEXT,usage_recorded_at INTEGER,usage_prompt_tokens INTEGER,usage_completion_tokens INTEGER,usage_cached_prompt_tokens INTEGER,usage_cache_creation_tokens INTEGER,effort TEXT); CREATE TABLE IF NOT EXISTS transcript(seq INTEGER PRIMARY KEY AUTOINCREMENT,session TEXT NOT NULL REFERENCES sessions(id),payload BLOB NOT NULL,timestamp INTEGER,provider TEXT,thought_ms INTEGER,row_class TEXT CHECK(row_class IN ('user','image_fit','other'))); CREATE INDEX IF NOT EXISTS transcript_session ON transcript(session,seq); CREATE INDEX IF NOT EXISTS transcript_images ON transcript(session,seq) WHERE instr(payload,CAST('stored_data' AS BLOB))>0;"
            <> images.schema
            <> requests.schema
            <> usage_hours.schema
            <> operations.schema
            <> "CREATE TABLE IF NOT EXISTS transcript_calls(session TEXT NOT NULL REFERENCES sessions(id),call_id TEXT NOT NULL,seq INTEGER NOT NULL REFERENCES transcript(seq),name TEXT NOT NULL,call_index INTEGER NOT NULL,arguments_bytes INTEGER NOT NULL,PRIMARY KEY(session,call_id,seq)); CREATE INDEX IF NOT EXISTS transcript_calls_position ON transcript_calls(session,seq); CREATE INDEX IF NOT EXISTS transcript_calls_seq ON transcript_calls(seq);"
            <> "CREATE TABLE IF NOT EXISTS transcript_traces(session TEXT NOT NULL REFERENCES sessions(id),cell_id TEXT NOT NULL,payload TEXT NOT NULL,PRIMARY KEY(session,cell_id));"
            <> "CREATE TABLE IF NOT EXISTS transcript_quarantine(seq INTEGER PRIMARY KEY,session TEXT NOT NULL REFERENCES sessions(id),payload BLOB NOT NULL,healed_at INTEGER NOT NULL); CREATE INDEX IF NOT EXISTS transcript_quarantine_session ON transcript_quarantine(session);"
            <> "CREATE TABLE IF NOT EXISTS session_profile_renames(session TEXT NOT NULL REFERENCES sessions(id),from_name TEXT NOT NULL,to_name TEXT NOT NULL,through_seq INTEGER NOT NULL); CREATE INDEX IF NOT EXISTS session_profile_renames_session ON session_profile_renames(session);"
            <> "CREATE TABLE IF NOT EXISTS session_prompts(session TEXT NOT NULL REFERENCES sessions(id),kind TEXT NOT NULL CHECK(kind IN ('known','pinned')),instructions TEXT NOT NULL,context BLOB NOT NULL,tools TEXT,head INTEGER,PRIMARY KEY(session,kind));"
            <> "CREATE TABLE IF NOT EXISTS session_profiles(session TEXT NOT NULL REFERENCES sessions(id),provider TEXT NOT NULL,PRIMARY KEY(session,provider)) WITHOUT ROWID; CREATE INDEX IF NOT EXISTS session_profiles_provider ON session_profiles(provider);"
            <> "CREATE TABLE IF NOT EXISTS session_side_questions(session TEXT PRIMARY KEY REFERENCES sessions(id),id TEXT NOT NULL,question TEXT NOT NULL,asked_at INTEGER NOT NULL,dismissed INTEGER NOT NULL DEFAULT 0 CHECK(dismissed IN (0,1)),status TEXT NOT NULL CHECK(status IN ('running','answered','failed','cancelled')),answer TEXT,checkpoint INTEGER,failure TEXT,continuation_status TEXT CHECK(continuation_status IN ('none','continuing','continued')),continuation_session TEXT);"
            <> creation_schema,
        ))
        use _ <- result.try(operations.recover_compactions_in(db))
        use _ <- result.try(conversation_columns.apply(db))
        use _ <- result.try(store.exec(
          db,
          "CREATE INDEX IF NOT EXISTS transcript_uploads ON transcript(session,seq) WHERE row_class='user' AND instr(payload,CAST('user_image' AS BLOB))>0;",
        ))
        use _ <- result.try(session_configuration.initialise_in(db))
        use _ <- result.try(session_workspace.initialise_in(db))
        use _ <- result.try(
          store.add_columns(db, "sessions", [
            #("preview_text", "TEXT NOT NULL DEFAULT ''"),
            #("preview_truncated", "INTEGER NOT NULL DEFAULT 0"),
            #("preview_position", "INTEGER NOT NULL DEFAULT 0"),
            #("transcript_count", "INTEGER"),
            #("title_by_model", "INTEGER NOT NULL DEFAULT 0"),
            #("auto_title_attempted", "INTEGER NOT NULL DEFAULT 0"),
            #("acp", "INTEGER NOT NULL DEFAULT 0"),
            #("acp_overlay_identities", "TEXT NOT NULL DEFAULT '[]'"),
          ]),
        )
        use _ <- result.try(
          store.add_columns(db, "transcript", [
            #("summary_indexed", "INTEGER NOT NULL DEFAULT 0"),
            #("progress_call_id", "TEXT"),
            #("tool_title", "TEXT"),
            #("tool_failed", "INTEGER"),
            #("produced_by", "INTEGER"),
            #("first_sent_by", "INTEGER"),
          ]),
        )
        // Rows written before calls were linked stay unlinked: `since` is
        // the last of them, and no call claims to have first sent them.
        use _ <- result.try(store.exec(
          db,
          "CREATE TABLE IF NOT EXISTS transcript_links(since INTEGER NOT NULL); INSERT INTO transcript_links(since) SELECT (SELECT COALESCE(MAX(seq),0) FROM transcript) WHERE NOT EXISTS (SELECT 1 FROM transcript_links); CREATE INDEX IF NOT EXISTS transcript_unsent ON transcript(session,seq) WHERE first_sent_by IS NULL",
        ))
        use _ <- result.try(store.exec(
          db,
          "UPDATE sessions SET transcript_count=(SELECT COUNT(*) FROM transcript WHERE session=sessions.id) WHERE transcript_count IS NULL; CREATE TRIGGER IF NOT EXISTS transcript_summary_insert AFTER INSERT ON transcript BEGIN UPDATE sessions SET transcript_count=COALESCE(transcript_count,0)+1 WHERE id=NEW.session; END; CREATE TRIGGER IF NOT EXISTS transcript_summary_delete AFTER DELETE ON transcript BEGIN UPDATE sessions SET transcript_count=transcript_count-1 WHERE id=OLD.session; END",
        ))
        use _ <- result.try(store.exec(
          db,
          "DROP INDEX IF EXISTS transcript_calls_pending; DROP INDEX IF EXISTS transcript_summary_pending; CREATE INDEX IF NOT EXISTS transcript_entries_pending ON transcript(seq) WHERE calls_indexed=0 OR summary_indexed=0",
        ))
        use _ <- result.try(shell_commands.initialise_in(db))
        use _ <- result.try(operations.initialise(db))
        use _ <- result.try(operations.abandon_unfinished(db))
        // An editor's interrupted turn is not continued after a restart: the
        // editor sends a new prompt once it resumes.
        use _ <- result.try(
          store.run(
            db,
            "UPDATE sessions SET stage="
              <> session_info.stage_sql(Interrupted)
              <> " WHERE acp=1 AND stage IN ("
              <> session_info.stage_sql(Model)
              <> ","
              <> session_info.stage_sql(Tool)
              <> ")",
            [],
          ),
        )
        use _ <- result.try(
          store.run(
            db,
            "UPDATE sessions SET deletion_id=NULL WHERE deletion_id IS NOT NULL",
            [],
          ),
        )
        use _ <- result.try(recover_sessions(db))
        store.exec(
          db,
          "CREATE INDEX IF NOT EXISTS sessions_activity ON sessions(activity_seq DESC)",
        )
      })
    }),
  )
  // A session's waiting inputs are its inbox rows.
  use _ <- result.try(mail.initialise(store))
  index_saved_entries(store)
}

/// Maintain bounded preview and call metadata in the source commit.
pub fn index_entry_in(
  db: sqlight.Connection,
  session: String,
  position: Int,
  input: types.Input,
  kind: Option(transcript.Kind),
) -> Result(Nil, String) {
  use _ <- result.try(
    events.calls(input)
    |> list.index_map(fn(call, index) { #(call, index) })
    |> list.try_each(fn(indexed) {
      let #(call, index) = indexed
      store.run(
        db,
        "INSERT OR IGNORE INTO transcript_calls(session,call_id,seq,name,call_index,arguments_bytes) VALUES(?,?,?,?,?,?)",
        [
          sqlight.text(session),
          sqlight.text(call.id),
          sqlight.int(position),
          sqlight.text(call.name),
          sqlight.int(index),
          sqlight.int(string.byte_size(
            transcript.argument_json(call.arguments) |> json.to_string,
          )),
        ],
      )
    }),
  )
  index_preview_in(db, session, position, input, kind)
}

fn index_preview_in(
  db: sqlight.Connection,
  session: String,
  position: Int,
  input: types.Input,
  kind: Option(transcript.Kind),
) -> Result(Nil, String) {
  use _ <- result.try(case latest_user([#(input, kind)]) {
    None -> Ok(Nil)
    Some(text) -> {
      let prefix = scalars.take(text, 256)
      store.run(
        db,
        "UPDATE sessions SET preview_text=?,preview_truncated=?,preview_position=? WHERE id=? AND preview_position<?",
        [
          sqlight.text(prefix),
          sqlight.int(case prefix == text {
            True -> 0
            False -> 1
          }),
          sqlight.int(position),
          sqlight.text(session),
          sqlight.int(position),
        ],
      )
    }
  })
  store.run(
    db,
    "UPDATE transcript SET calls_indexed=1,summary_indexed=1 WHERE seq=? AND session=?",
    [sqlight.int(position), sqlight.text(session)],
  )
}

/// Point the preview at `latest`, the newest user text among the rows that
/// remain, once rows after `position` were removed. `index_entry_in` only moves
/// a preview forward, so a removal has to reset it.
pub fn reset_preview_in(
  db: sqlight.Connection,
  session: String,
  latest: Option(String),
  position: Int,
) -> Result(Nil, String) {
  let text = option.unwrap(latest, "")
  let prefix = scalars.take(text, 256)
  store.run(
    db,
    "UPDATE sessions SET preview_text=?,preview_truncated=?,preview_position=? WHERE id=?",
    [
      sqlight.text(prefix),
      sqlight.int(case prefix == text {
        True -> 0
        False -> 1
      }),
      sqlight.int(case latest {
        Some(_) -> position
        None -> 0
      }),
      sqlight.text(session),
    ],
  )
}

/// Replaces an unreadable saved row with a note saying so and moves its bytes
/// to `transcript_quarantine`; returns the note.
pub fn heal_in(
  db: sqlight.Connection,
  session: String,
  position: Int,
  payload: BitArray,
) -> Result(types.Input, String) {
  let body =
    "A transcript item here could not be read and was set aside (row "
    <> int.to_string(position)
    <> ")."
  let note = types.User("<system-note>" <> body <> "</system-note>")
  let healed_kind = transcript.Note("note", body)
  use _ <- result.try(
    store.run(
      db,
      "INSERT OR IGNORE INTO transcript_quarantine(seq,session,payload,healed_at) VALUES(?,?,?,unixepoch())",
      [sqlight.int(position), sqlight.text(session), sqlight.blob(payload)],
    ),
  )
  use _ <- result.try(
    store.run(
      db,
      "UPDATE transcript SET payload=?,row_class=?,row_kind=? WHERE seq=?",
      [
        sqlight.blob(codec.pack(note)),
        sqlight.text(transcript.row_class(note)),
        sqlight.text(transcript.kind_json(healed_kind)),
        sqlight.int(position),
      ],
    ),
  )
  io.println_error(
    "transcript row "
    <> int.to_string(position)
    <> " of session "
    <> session
    <> " could not be read; its bytes moved to transcript_quarantine",
  )
  Ok(note)
}

/// Moves saved rows of `session` by (from, to) seqs, and with them the rows
/// other tables key by seq. Positions stay; only what sits at them changes.
fn move_rows_in(
  db: sqlight.Connection,
  session: String,
  moves: List(#(Int, Int)),
) -> Result(Nil, String) {
  use <- bool.guard(moves == [], Ok(Nil))
  let from = list.map(moves, fn(move) { move.0 })
  let marks = marks(from)
  let keyed = [sqlight.text(session), ..list.map(from, sqlight.int)]
  use rows <- result.try(store.rows(
    db,
    "SELECT seq,payload,timestamp,provider,thought_ms,row_class,turn_id,calls_indexed,summary_indexed,phase,stamped,row_kind FROM transcript WHERE session=? AND seq IN ("
      <> marks
      <> ")",
    keyed,
    moved_row_decoder(),
  ))
  use _ <- result.try(
    list.try_each(moves, fn(move) {
      case list.find(rows, fn(row) { row.0 == move.0 }) {
        Error(_) -> Error("transcript row to move is missing")
        Ok(#(_, values)) ->
          store.run(
            db,
            "UPDATE transcript SET payload=?,timestamp=?,provider=?,thought_ms=?,row_class=?,turn_id=?,calls_indexed=?,summary_indexed=?,phase=?,stamped=?,row_kind=? WHERE session=? AND seq=?",
            list.append(values, [sqlight.text(session), sqlight.int(move.1)]),
          )
      }
    }),
  )
  let remap = fn(column) {
    column
    <> "=CASE "
    <> column
    <> string.repeat(" WHEN ? THEN ?", list.length(moves))
    <> " END"
  }
  let pairs =
    list.flat_map(moves, fn(move) { [sqlight.int(move.0), sqlight.int(move.1)] })
  use _ <- result.try(
    list.try_each(
      [
        "transcript_calls", "submission_events", "continuation_markers",
        "provider_requests",
      ],
      fn(table) {
        store.run(
          db,
          "UPDATE "
            <> table
            <> " SET "
            <> remap("seq")
            <> " WHERE session=? AND seq IN ("
            <> marks
            <> ")",
          list.append(pairs, keyed),
        )
      },
    ),
  )
  use _ <- result.try(store.run(
    db,
    "UPDATE operations SET "
      <> remap("committed_seq")
      <> " WHERE committed_seq IN ("
      <> marks
      <> ")",
    list.append(pairs, list.map(from, sqlight.int)),
  ))
  // A quarantined row is keyed by its seq, so moved ones step aside first.
  use _ <- result.try(store.run(
    db,
    "UPDATE transcript_quarantine SET seq=-seq WHERE session=? AND seq IN ("
      <> marks
      <> ")",
    keyed,
  ))
  store.run(
    db,
    "UPDATE transcript_quarantine SET "
      <> remap("seq")
      <> " WHERE session=? AND seq<0",
    list.append(
      list.flat_map(moves, fn(move) {
        [sqlight.int(-move.0), sqlight.int(move.1)]
      }),
      [sqlight.text(session)],
    ),
  )
}

/// One `?` per value, for an `IN (...)` list.
fn marks(values: List(a)) -> String {
  string.join(list.map(values, fn(_) { "?" }), ",")
}

fn moved_row_decoder() -> decode.Decoder(#(Int, List(sqlight.Value))) {
  use seq <- decode.field(0, decode.int)
  use payload <- decode.field(1, decode.bit_array)
  use timestamp <- decode.field(2, decode.optional(decode.int))
  use provider <- decode.field(3, decode.optional(decode.string))
  use thought_ms <- decode.field(4, decode.optional(decode.int))
  use row_class <- decode.field(5, decode.optional(decode.string))
  use turn_id <- decode.field(6, decode.optional(decode.string))
  use calls_indexed <- decode.field(7, decode.int)
  use summary_indexed <- decode.field(8, decode.int)
  use phase <- decode.field(9, decode.optional(decode.string))
  use stamped <- decode.field(10, decode.int)
  use row_kind <- decode.field(11, decode.optional(decode.string))
  decode.success(
    #(seq, [
      sqlight.blob(payload),
      sqlight.nullable(sqlight.int, timestamp),
      sqlight.nullable(sqlight.text, provider),
      sqlight.nullable(sqlight.int, thought_ms),
      sqlight.nullable(sqlight.text, row_class),
      sqlight.nullable(sqlight.text, turn_id),
      sqlight.int(calls_indexed),
      sqlight.int(summary_indexed),
      sqlight.nullable(sqlight.text, phase),
      sqlight.int(stamped),
      sqlight.nullable(sqlight.text, row_kind),
    ]),
  )
}

/// Saves the moves `tool_results.settle_entries` made to a loaded transcript.
pub fn move_rows(
  store: store.Store,
  session: String,
  moves: List(#(Int, Int)),
) -> Result(Nil, String) {
  use <- bool.guard(moves == [], Ok(Nil))
  store.query(store, fn(db) {
    store.transaction(db, fn() { move_rows_in(db, session, moves) })
  })
}

/// Settles the rows since the calls that `inputs` answer, so a note saved
/// while those calls ran moves after their results. Rows that cannot be read
/// leave the transcript as it is.
fn settle_results_in(
  db: sqlight.Connection,
  session: String,
  inputs: List(types.Input),
) -> Result(Nil, String) {
  let answered = tool_results.answered(inputs)
  use <- bool.guard(answered == [], Ok(Nil))
  use start <- result.try(store.one(
    db,
    "SELECT MIN(seq) FROM (SELECT MAX(seq) AS seq FROM transcript_calls WHERE session=? AND call_id IN ("
      <> marks(answered)
      <> ") GROUP BY call_id)",
    [sqlight.text(session), ..list.map(answered, sqlight.text)],
    decode.field(0, decode.optional(decode.int), decode.success),
    "tool call position",
  ))
  case start {
    None -> Ok(Nil)
    Some(start) -> settle_since_in(db, session, start)
  }
}

fn settle_since_in(
  db: sqlight.Connection,
  session: String,
  start: Int,
) -> Result(Nil, String) {
  use rows <- result.try(
    store.rows(
      db,
      "SELECT seq,payload,row_class FROM transcript WHERE session=? AND seq>=? ORDER BY seq",
      [sqlight.text(session), sqlight.int(start)],
      {
        use seq <- decode.field(0, decode.int)
        use payload <- decode.field(1, decode.bit_array)
        use row_class <- decode.field(2, decode.optional(decode.string))
        decode.success(#(seq, payload, row_class))
      },
    ),
  )
  let entries =
    list.try_map(rows, fn(row) {
      let #(seq, payload, row_class) = row
      // Only provider items and tool results are read; any other row only
      // has to stay a row that is neither.
      let input = case row_class {
        Some("other") | None -> codec.unpack(payload, unread)
        Some(_) -> Ok(types.User(""))
      }
      use input <- result.map(input)
      transcript.Entry(
        input,
        None,
        None,
        None,
        Some(transcript.SourceRef(session, seq)),
        None,
        False,
      )
    })
  case entries {
    Error(_) -> Ok(Nil)
    Ok(entries) ->
      move_rows_in(db, session, tool_results.settle_entries(entries).1)
  }
}

/// Index saved rows in bounded store turns. Indexed rows are skipped, so
/// an interrupted startup resumes its scan instead of loading the whole ledger.
fn index_saved_entries(ledger: store.Store) -> Result(Nil, String) {
  use count <- result.try(
    store.query(ledger, fn(db) {
      store.transaction(db, fn() {
        use rows <- result.try(
          store.rows(
            db,
            "SELECT seq,session,payload,calls_indexed,row_kind FROM transcript WHERE calls_indexed=0 OR summary_indexed=0 ORDER BY seq LIMIT 128",
            [],
            {
              use position <- decode.field(0, decode.int)
              use session <- decode.field(1, decode.string)
              use payload <- decode.field(2, decode.bit_array)
              use calls_indexed <- decode.field(3, sqlight.decode_bool())
              use kind <- decode.field(4, saved_kind())
              decode.success(#(position, session, payload, calls_indexed, kind))
            },
          ),
        )
        use _ <- result.try(
          list.try_each(rows, fn(row) {
            use input <- result.try(case codec.unpack(row.2, unread) {
              Ok(input) -> Ok(input)
              Error(Nil) -> heal_in(db, row.1, row.0, row.2)
            })
            case row.3 {
              True -> index_preview_in(db, row.1, row.0, input, row.4)
              False -> index_entry_in(db, row.1, row.0, input, row.4)
            }
          }),
        )
        Ok(list.length(rows))
      })
    }),
  )
  case count == 128 {
    True -> index_saved_entries(ledger)
    False -> Ok(Nil)
  }
}

fn recovery_decoder() -> decode.Decoder(#(String, String, Int)) {
  use id <- decode.field(0, decode.string)
  use title <- decode.field(1, decode.string)
  use activity_seq <- decode.field(2, decode.int)
  decode.success(#(id, title, activity_seq))
}

fn recover_sessions(db: sqlight.Connection) -> Result(Nil, String) {
  use sessions <- result.try(store.rows(
    db,
    "SELECT id,COALESCE(title,''),COALESCE(activity_seq,-1) FROM sessions WHERE activity_seq IS NULL OR title IS NULL OR title=''",
    [],
    recovery_decoder(),
  ))
  list.try_each(sessions, fn(session) {
    let #(id, saved_title, activity_seq) = session
    use last_seq <- result.try(store.one(
      db,
      "SELECT COALESCE(MAX(seq),0) FROM transcript WHERE session=?",
      [sqlight.text(id)],
      decode.field(0, decode.int, decode.success),
      "could not recover session activity",
    ))
    use recovered_title <- result.try(
      case
        saved_title == ""
        || { saved_title == "new session" && activity_seq < 0 }
      {
        False -> Ok(saved_title)
        True ->
          store.rows(
            db,
            "SELECT payload,row_kind FROM transcript WHERE session=? ORDER BY seq",
            [sqlight.text(id)],
            {
              use payload <- decode.field(0, decode.bit_array)
              use kind <- decode.field(1, saved_kind())
              decode.success(#(payload, kind))
            },
          )
          |> result.map(fn(rows) {
            rows
            |> list.filter_map(fn(row) {
              codec.unpack(row.0, unread)
              |> result.map(fn(input) { #(input, row.1) })
            })
            |> latest_user
            |> title_or_default
          })
      },
    )
    store.run(
      db,
      "UPDATE sessions SET title=?,activity_seq=CASE WHEN activity_seq IS NULL THEN ? ELSE activity_seq END WHERE id=?",
      [
        sqlight.text(recovered_title),
        sqlight.int(last_seq),
        sqlight.text(id),
      ],
    )
  })
}

pub fn assign_provider(
  store: store.Store,
  provider: String,
) -> Result(Nil, String) {
  store.write(
    store,
    "UPDATE sessions SET provider=? WHERE provider IS NULL OR provider=''",
    [sqlight.text(provider)],
  )
}

/// A session's note that its rows up to `through` tagged `from` were written
/// by the profile now named `to`, or by a profile that is gone when `to` is
/// `retired`.
pub type ProfileRename {
  ProfileRename(from: String, to: String, through: Int)
}

/// Moves every session on a renamed profile to its new name. Rewriting the
/// provider tag of each row would rewrite every payload, so each session with
/// rows from it (`session_profiles`, whether it still runs on it or not) notes
/// the rename instead, and its rows are read under the new name. The
/// configuration revision moves too, so a client holding the old name reads
/// again.
///
/// Rows belong to the profile that wrote them, not to its name. A rename never
/// takes a name a profile holds, so rows already tagged `to` were written by a
/// profile that is gone, and they are retired first: the renamed profile does
/// not take them over.
pub fn rename_provider(
  store: store.Store,
  from: String,
  to: String,
) -> Result(Nil, String) {
  store.query(store, fn(db) {
    store.transaction(db, fn() {
      use _ <- result.try(retire_in(db, to))
      // Notes already naming `from` now name `to`, so one note is one step.
      use _ <- result.try(
        store.run(
          db,
          "UPDATE session_profile_renames SET to_name=? WHERE to_name=?",
          [sqlight.text(to), sqlight.text(from)],
        ),
      )
      use _ <- result.try(
        store.run(
          db,
          "INSERT INTO session_profile_renames(session,from_name,to_name,through_seq) SELECT session,?,?,(SELECT COALESCE(MAX(seq),0) FROM transcript) FROM session_profiles WHERE provider=?",
          [sqlight.text(from), sqlight.text(to), sqlight.text(from)],
        ),
      )
      store.run(
        db,
        "UPDATE sessions SET provider=?,config_revision=config_revision+1 WHERE provider=?",
        [sqlight.text(to), sqlight.text(from)],
      )
    })
  })
}

/// Retires a deleted profile's rows: they belong to no profile now, and a
/// profile that later takes the name does not take them over.
pub fn retire_provider(
  store: store.Store,
  name: String,
) -> Result(Nil, String) {
  store.query(store, fn(db) {
    store.transaction(db, fn() { retire_in(db, name) })
  })
}

/// Notes that rows tagged `name`, and rows a rename gave to `name`, belong to
/// no profile (`retired`).
fn retire_in(db: sqlight.Connection, name: String) -> Result(Nil, String) {
  use _ <- result.try(
    store.run(
      db,
      "UPDATE session_profile_renames SET to_name=? WHERE to_name=?",
      [sqlight.text(retired), sqlight.text(name)],
    ),
  )
  store.run(
    db,
    "INSERT INTO session_profile_renames(session,from_name,to_name,through_seq) SELECT session,?,?,(SELECT COALESCE(MAX(seq),0) FROM transcript) FROM session_profiles WHERE provider=?",
    [sqlight.text(name), sqlight.text(retired), sqlight.text(name)],
  )
}

/// The profile name of a row whose profile is gone. No profile has an empty
/// name, so such a row never replays to one.
pub const retired = ""

/// The renames a session noted, oldest first.
pub fn profile_renames(
  store: store.Store,
  session: String,
) -> Result(List(ProfileRename), String) {
  store.read(
    store,
    "SELECT from_name,to_name,through_seq FROM session_profile_renames WHERE session=? ORDER BY through_seq",
    [sqlight.text(session)],
    {
      use from <- decode.field(0, decode.string)
      use to <- decode.field(1, decode.string)
      use through <- decode.field(2, decode.int)
      decode.success(ProfileRename(from, to, through))
    },
  )
}

/// The profile a row tagged `provider` at `seq` belongs to now: the earliest
/// note that covers it, since a later one renamed a profile that reused the
/// name. `retired` when that profile is gone.
pub fn renamed(
  renames: List(ProfileRename),
  provider: String,
  seq: Int,
) -> String {
  list.find(renames, fn(rename) {
    rename.from == provider && seq <= rename.through
  })
  |> result.map(fn(rename) { rename.to })
  |> result.unwrap(provider)
}

pub fn assign_session_provider(
  store: store.Store,
  id: String,
  provider: String,
) -> Result(Nil, String) {
  store.write(
    store,
    "UPDATE sessions SET provider=? WHERE id=? AND (provider IS NULL OR provider='')",
    [sqlight.text(provider), sqlight.text(id)],
  )
}

pub fn list(store: store.Store) -> Result(List(Info), String) {
  store.read(
    store,
    "SELECT "
      <> session_rows.info_columns
      <> " FROM sessions WHERE stage!="
      <> session_info.stage_sql(Importing)
      <> " ORDER BY activity_seq DESC,rowid DESC",
    [],
    session_rows.info_decoder(),
  )
}

/// When each session last committed a turn, or was created, in milliseconds.
pub fn activity(store: store.Store) -> Result(List(#(String, Int)), String) {
  store.read(
    store,
    "SELECT id,COALESCE(activity_at,created_at,0) FROM sessions WHERE stage!="
      <> session_info.stage_sql(Importing),
    [],
    {
      use id <- decode.field(0, decode.string)
      use at <- decode.field(1, decode.int)
      decode.success(#(id, at))
    },
  )
}

/// Remove a stopped, claimed member and its dependent records atomically.
pub fn delete_claimed(
  ledger: store.Store,
  id: String,
  claim: family.DeletionClaim,
  cleaners: List(fn(sqlight.Connection, String) -> Result(Nil, String)),
) -> Result(Nil, String) {
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use token <- result.try(store.one(
        db,
        "SELECT deletion_id FROM sessions WHERE id=?",
        [sqlight.text(id)],
        decode.field(0, decode.optional(decode.string), decode.success),
        "session not found",
      ))
      use _ <- result.try(case token == Some(claim.token) {
        True -> Ok(Nil)
        False -> Error("deletion claim changed")
      })
      use children <- result.try(store.one(
        db,
        "SELECT COUNT(*) FROM session_family WHERE parent=?",
        [sqlight.text(id)],
        decode.field(0, decode.int, decode.success),
        "family unavailable",
      ))
      use _ <- result.try(case children {
        0 -> Ok(Nil)
        _ -> Error("a captured child could not be removed")
      })
      delete_in(db, id, cleaners)
    })
  })
}

fn delete_in(
  db: sqlight.Connection,
  id: String,
  cleaners: List(fn(sqlight.Connection, String) -> Result(Nil, String)),
) -> Result(Nil, String) {
  use _ <- result.try(operations.cancel_in(db, id))
  use _ <- result.try(operations.finish_deleted_session_in(db, id))
  use _ <- result.try(
    store.run(
      db,
      "INSERT INTO session_creation(session_id,deleted_at) VALUES(?,?) ON CONFLICT(session_id) DO UPDATE SET deleted_at=excluded.deleted_at",
      [sqlight.text(id), sqlight.int(usage.now())],
    ),
  )
  use hashes <- result.try(images.session_hashes(db, id))
  use tables <- result.try(store.rows(
    db,
    "SELECT name FROM sqlite_master WHERE type='table'",
    [],
    decode.field(0, decode.string, decode.success),
  ))
  use _ <- result.try(case list.contains(tables, "session_family") {
    True -> family.changed_in(db, id)
    False -> Ok(Nil)
  })
  use cell_hashes <- result.try(case list.contains(tables, "cells") {
    True -> journal.session_hashes(db, id)
    False -> Ok([])
  })
  use _ <- result.try(
    list.try_each(
      [
        "shell_command_output",
        "shell_commands",
        "transcript_calls",
        "transcript_traces",
        "transcript_quarantine",
        "transcript",
        "submission_events",
        "continuation_markers",
        "provider_requests",
        "session_extensions",
        "session_selection",
        "session_family",
        "session_profile_renames",
        "session_profiles",
        "session_prompts",
        "session_side_questions",
      ],
      fn(table) {
        case list.contains(tables, table) {
          False -> Ok(Nil)
          True ->
            store.run(db, "DELETE FROM " <> table <> " WHERE session=?", [
              sqlight.text(id),
            ])
        }
      },
    ),
  )
  // Cell rows stay until here: deleting them feeds the image reference count
  // released below, in this transaction.
  use _ <- result.try(case list.contains(tables, "cells") {
    True -> cell_storage.delete_session(db, id)
    False -> Ok(Nil)
  })
  use _ <- result.try(list.try_each(cleaners, fn(clean) { clean(db, id) }))
  use _ <- result.try(
    store.run(db, "DELETE FROM sessions WHERE id=?", [sqlight.text(id)]),
  )
  images.release(db, list.append(hashes, cell_hashes) |> list.unique)
}

/// Trusted agent creation still commits membership with its session row.
pub fn create_child(
  ledger: store.Store,
  info: Info,
  parent: String,
  name: String,
  verifier: String,
) -> Result(#(Info, identity.Member), Refusal) {
  use limits <- result.try(family.limits() |> refusal.storage)
  store.query(ledger, fn(db) {
    store.transaction_with(db, refusal.Unavailable, fn() {
      use above <- result.try(
        session_configuration.read_in(db, parent) |> refusal.storage,
      )
      use _ <- result.try(family.open_in(db, parent))
      let child_cwd = case string.trim(info.cwd) {
        "" -> above.workspace
        given -> given
      }
      let info = Info(..info, cwd: child_cwd)
      use _ <- result.try(create_in(db, info) |> refusal.storage)
      use member <- result.try(family.link_in(db, info.id, parent, name, limits))
      use _ <- result.try(
        case string.trim(verifier) {
          "" -> Ok(Nil)
          command ->
            store.run(
              db,
              "UPDATE session_family SET verifier=? WHERE session=?",
              [sqlight.text(command), sqlight.text(info.id)],
            )
        }
        |> refusal.storage,
      )
      Ok(#(info, member))
    })
  })
}

pub fn create(store: store.Store, info: Info) -> Result(Nil, String) {
  store.query(store, create_in(_, info))
}

fn create_in(db: sqlight.Connection, info: Info) -> Result(Nil, String) {
  store.run(
    db,
    "INSERT INTO sessions(id,title,cwd,provider,model,protocol,fast,cyber_access,activity_seq,last_assistant_at,effort,created_at,activity_at) SELECT ?,?,?,?,?,?,?,?,COALESCE(MAX(activity_seq),0)+1,?,?,?,? FROM sessions",
    [
      sqlight.text(info.id),
      sqlight.text(info.title),
      sqlight.text(info.cwd),
      sqlight.text(info.provider),
      sqlight.text(info.model),
      sqlight.text(protocol(info.protocol)),
      sqlight.int(case info.fast {
        True -> 1
        False -> 0
      }),
      sqlight.nullable(sqlight.text, info.cyber_access),
      sqlight.nullable(sqlight.int, info.last_assistant_at),
      sqlight.nullable(sqlight.text, info.effort),
      sqlight.int(usage.now()),
      sqlight.int(usage.now()),
    ],
  )
}

pub fn protocol(protocol: types.Protocol) -> String {
  types.protocol_name(protocol)
}

/// Whether the session's title is a name the model chose, which later
/// messages leave alone.
pub fn title_by_model_in(
  db: sqlight.Connection,
  id: String,
) -> Result(Bool, String) {
  store.one(
    db,
    "SELECT title_by_model FROM sessions WHERE id=?",
    [sqlight.text(id)],
    decode.field(0, sqlight.decode_bool(), decode.success),
    "session not found",
  )
}

/// Makes `name` the session's title, as the model's own choice.
pub fn set_model_title_in(
  db: sqlight.Connection,
  id: String,
  name: String,
) -> Result(Nil, String) {
  store.run(db, "UPDATE sessions SET title=?,title_by_model=1 WHERE id=?", [
    sqlight.text(name),
    sqlight.text(id),
  ])
}

pub fn title(text: String) -> String {
  case excerpt(text, 80) {
    "" -> "new session"
    clean -> clean
  }
}

/// One line of display-safe text: control and invisible characters become
/// spaces, runs of whitespace collapse, and anything past `limit` graphemes is
/// cut with an ellipsis.
pub fn excerpt(text: String, limit: Int) -> String {
  let clean = session_configuration.clean_name(text) |> option.unwrap("")
  case scalars.length(clean) > limit {
    True -> scalars.take(clean, limit - 1) <> "…"
    False -> clean
  }
}

fn has_visible_assistant(inputs: List(types.Input)) -> Bool {
  list.any(inputs, fn(input) {
    option.is_some(events.visible_assistant_text(input))
  })
}

/// Whether one committed input is a row the model itself produced: an
/// assistant message or a replayed provider item, including a tool call. The
/// first such row of a commit is the transcript row that commit links to.
fn is_assistant_row(input: types.Input) -> Bool {
  case input {
    types.Replay(_) | types.Assistant(_) -> True
    _ -> False
  }
}

/// The newest message a person wrote, among rows with their kinds. Notes are
/// the daemon talking and mail comes from other agents or outside, so neither
/// names a session. A skill activation reads as the command the person typed,
/// not the prompt it submitted. A row with no kind is what a person said.
pub fn latest_user(
  rows: List(#(types.Input, Option(transcript.Kind))),
) -> Option(String) {
  list.fold(rows, None, fn(latest, row) {
    case row.0 {
      types.User(text) | types.UserImage(text, _) ->
        case option.unwrap(row.1, transcript.Said(None)) {
          transcript.Said(shown) -> Some(option.unwrap(shown, text))
          transcript.Activation(line, _) -> Some(line)
          _ -> latest
        }
      _ -> latest
    }
  })
}

/// A stored row kind; a row with none, or one this daemon did not write, has
/// none.
pub fn saved_kind() -> decode.Decoder(Option(transcript.Kind)) {
  decode.optional(decode.string)
  |> decode.map(fn(text) {
    option.then(text, fn(text) {
      transcript.parse_kind(text) |> option.from_result
    })
  })
}

/// The title `latest_user` suggests: its text, or the default title.
pub fn title_or_default(user: Option(String)) -> String {
  case user {
    Some(text) -> title(text)
    None -> "new session"
  }
}

pub fn load_entries(
  store: store.Store,
  id: String,
) -> Result(List(transcript.Entry), String) {
  load_sources(store, id)
  |> result.map(fn(rows) { list.map(rows, fn(row) { row.entry }) })
}

/// The entries through seq `upper`, which must be the session's newest row
/// when it was committed: an error when the read ends anywhere else.
pub fn load_entries_through(
  store: store.Store,
  id: String,
  upper: Int,
) -> Result(List(transcript.Entry), String) {
  use pages <- result.try(source_pages(store, id, -1, upper, []))
  let newest = case pages {
    [page, ..] -> list.last(page) |> result.map(fn(row) { row.0 })
    [] -> Error(Nil)
  }
  use <- bool.guard(
    newest != Ok(upper) && !{ upper == 0 && newest == Error(Nil) },
    Error("the transcript read ended before its committed boundary"),
  )
  // Newest first, so each image fit reaches the rows before it as they are
  // decoded; prepending leaves the entries chronological.
  let read = image_store.reader(storage.host(store))
  list.try_fold(pages, #([], image_fit.replacements()), fn(acc, page) {
    list.try_fold(list.reverse(page), acc, fn(acc, row) {
      let #(entries, replacements) = acc
      use sourced <- result.map(codec.sourced_entry(id, row, read))
      let entry =
        transcript.Entry(
          ..sourced.entry,
          input: image_fit.apply_replacements(sourced.entry.input, replacements),
        )
      let replacements = case codec.unpack_fit(row.1, read) {
        Ok(fit) -> image_fit.add(replacements, fit)
        Error(_) -> replacements
      }
      #([entry, ..entries], replacements)
    })
  })
  |> result.map(fn(acc) { acc.0 })
}

/// The calls no tool result answers, oldest first: the ones a crash cut off.
/// A turn starts only once those are answered, so only the newest turn can
/// hold any: the read goes back from the newest row and stops at a row of an
/// older turn, rather than decoding the whole transcript.
pub fn unanswered_tool_calls(
  ledger: store.Store,
  session: String,
) -> Result(List(types.ToolCall), String) {
  open_back(
    ledger,
    session,
    9_223_372_036_854_775_807,
    Open(None, set.new(), set.new(), []),
  )
}

/// A backward read of the newest turn: its id once a row names one, the calls
/// a later result answers, the call ids already counted, and the calls found
/// open, oldest first.
type Open {
  Open(
    turn: Option(String),
    answered: set.Set(String),
    counted: set.Set(String),
    calls: List(types.ToolCall),
  )
}

fn open_back(
  ledger: store.Store,
  session: String,
  before: Int,
  open: Open,
) -> Result(List(types.ToolCall), String) {
  use rows <- result.try(
    store.snapshot(ledger, fn(db) {
      store.rows(
        db,
        "SELECT seq,payload,turn_id FROM transcript WHERE session=? AND seq<? AND (row_class IS NULL OR row_class='other') ORDER BY seq DESC LIMIT ?",
        [
          sqlight.text(session),
          sqlight.int(before),
          sqlight.int(scan_page_rows),
        ],
        {
          use seq <- decode.field(0, decode.int)
          use payload <- decode.field(1, decode.bit_array)
          use turn <- decode.field(2, decode.optional(decode.string))
          decode.success(#(seq, payload, turn))
        },
      )
    }),
  )
  let full = list.length(rows) == scan_page_rows
  case open_rows(rows, open), list.last(rows) {
    Continue(open), Ok(#(seq, _, _)) if full ->
      open_back(ledger, session, seq, open)
    Continue(open), _ | Stop(open), _ -> Ok(open.calls)
  }
}

fn open_rows(
  rows: List(#(Int, BitArray, Option(String))),
  open: Open,
) -> FoldStep(Open) {
  case rows {
    [] -> Continue(open)
    [#(_, _, Some(turn)), ..] if open.turn != None && open.turn != Some(turn) ->
      Stop(open)
    [#(_, payload, turn), ..rest] -> {
      let open = case open.turn {
        None -> Open(..open, turn: turn)
        Some(_) -> open
      }
      case codec.unpack(payload, unread) {
        Error(_) -> open_rows(rest, open)
        Ok(input) -> open_rows(rest, open_input(open, input))
      }
    }
  }
}

/// `open` after the input before the ones read: a result answers its call,
/// and a call no later result answers is open.
fn open_input(open: Open, input: types.Input) -> Open {
  case input {
    types.ToolOutput(id, _, _) ->
      Open(..open, answered: set.insert(open.answered, id))
    types.Replay(_) ->
      list.fold(list.reverse(events.calls(input)), open, fn(open, call) {
        case
          set.contains(open.answered, call.id)
          || set.contains(open.counted, call.id)
        {
          True -> open
          False ->
            Open(..open, counted: set.insert(open.counted, call.id), calls: [
              call,
              ..open.calls
            ])
        }
      })
    _ -> open
  }
}

/// The newest assistant text `run_id` wrote, or None when that turn wrote none.
pub fn last_assistant_text(
  ledger: store.Store,
  session: String,
  run_id: String,
) -> Result(Option(String), String) {
  scan_items(ledger, session, True, Some(run_id), None, fn(_, input) {
    case events.visible_assistant_text(input) {
      Some(text) -> Stop(Some(text))
      None -> Continue(None)
    }
  })
}

/// What a kernel adopting this session needs to know about its transcript.
pub type Held {
  Held(rows: Bool, tool_results: Bool)
}

pub fn held(ledger: store.Store, session: String) -> Result(Held, String) {
  use boundary <- result.try(history.snapshot(storage.host(ledger), session))
  use <- bool.guard(boundary.upper == 0, Ok(Held(False, False)))
  scan_items(ledger, session, False, None, False, fn(_, input) {
    case input {
      types.ToolOutput(..) -> Stop(True)
      _ -> Continue(False)
    }
  })
  |> result.map(Held(True, _))
}

/// Rows per page of `scan_items`.
const scan_page_rows = 64

/// Folds the session's provider items and tool results, the rows of class
/// `other`, oldest or newest first. With a `turn`, the fold stops at the first
/// row another turn wrote. Each page is decoded on its reader and only `acc`
/// comes back, so the caller never holds the transcript. Images are not read;
/// rows that do not decode are skipped.
fn scan_items(
  ledger: store.Store,
  session: String,
  newest_first: Bool,
  turn: Option(String),
  acc: a,
  step: fn(a, types.Input) -> FoldStep(a),
) -> Result(a, String) {
  let position = case newest_first {
    True -> 9_223_372_036_854_775_807
    False -> -1
  }
  scan_pages(ledger, session, newest_first, turn, position, acc, step)
}

fn scan_pages(
  ledger: store.Store,
  session: String,
  newest_first: Bool,
  turn: Option(String),
  position: Int,
  acc: a,
  step: fn(a, types.Input) -> FoldStep(a),
) -> Result(a, String) {
  let #(bound, order) = case newest_first {
    True -> #("seq<?", "DESC")
    False -> #("seq>?", "")
  }
  let page =
    store.snapshot(ledger, fn(db) {
      use rows <- result.map(
        store.rows(
          db,
          "SELECT seq,payload,turn_id FROM transcript WHERE session=? AND "
            <> bound
            <> " AND (row_class IS NULL OR row_class='other') ORDER BY seq "
            <> order
            <> " LIMIT ?",
          [
            sqlight.text(session),
            sqlight.int(position),
            sqlight.int(scan_page_rows),
          ],
          {
            use seq <- decode.field(0, decode.int)
            use payload <- decode.field(1, decode.bit_array)
            use row_turn <- decode.field(2, decode.optional(decode.string))
            decode.success(#(seq, payload, row_turn))
          },
        ),
      )
      #(
        scan_rows(rows, turn, acc, step),
        list.last(rows),
        list.length(rows) == scan_page_rows,
      )
    })
  case page {
    Error(error) -> Error(error)
    Ok(#(Stop(acc), _, _)) -> Ok(acc)
    Ok(#(Continue(acc), Ok(#(last, _, _)), True)) ->
      scan_pages(ledger, session, newest_first, turn, last, acc, step)
    Ok(#(Continue(acc), _, _)) -> Ok(acc)
  }
}

fn scan_rows(
  rows: List(#(Int, BitArray, Option(String))),
  turn: Option(String),
  acc: a,
  step: fn(a, types.Input) -> FoldStep(a),
) -> FoldStep(a) {
  case rows {
    [] -> Continue(acc)
    [#(_, _, Some(row_turn)), ..] if turn != None && turn != Some(row_turn) ->
      Stop(acc)
    [#(_, payload, _), ..rest] ->
      case codec.unpack(payload, unread) {
        Error(_) -> scan_rows(rest, turn, acc, step)
        Ok(input) ->
          case step(acc, input) {
            Continue(acc) -> scan_rows(rest, turn, acc, step)
            stop -> stop
          }
      }
  }
}

/// Captured append boundary shared by metadata and range reads.
pub type Snapshot =
  transcript.Snapshot

/// The history's boundary as the writer sees it: inside a run `query_then`
/// queued, right after that run's own commit and before any queued later.
pub fn committed_snapshot(
  ledger: store.Store,
  session: String,
) -> Result(Snapshot, String) {
  store.query(ledger, transcript_rows.snapshot(_, session))
}

/// Read durable entries with their SQLite identities in chronological order.
pub fn load_sources(
  store: store.Store,
  id: String,
) -> Result(List(transcript.SourcedEntry), String) {
  use upper <- result.try(
    store.snapshot(store, fn(db) {
      store.rows(
        db,
        "SELECT COALESCE(MAX(seq),-1) FROM transcript WHERE session=?",
        [sqlight.text(id)],
        decode.field(0, decode.int, decode.success),
      )
      |> result.map(fn(rows) { list.first(rows) |> result.unwrap(-1) })
    }),
  )
  use pages <- result.try(source_pages(store, id, -1, upper, []))
  let read = image_store.reader(storage.host(store))
  pages
  |> list.reverse
  |> list.flatten
  |> list.try_map(fn(row) {
    codec.sourced_entry(id, row, read)
    |> result.map(fn(entry) { #(entry, codec.unpack_fit(row.1, read)) })
  })
  |> result.map(fitted)
}

/// A loaded row, and the image fit it is when it is one.
type LoadedRow =
  #(transcript.SourcedEntry, Result(transcript.ImageFit, Nil))

/// Rows per store round trip. A transcript is read a page at a time so a
/// reader only ever holds one page of raw rows.
const load_page_rows = 128

/// The stored rows through `upper`, newest page first, each page oldest row
/// first. The reader sends them undecoded, so their payloads cross processes
/// as shared binaries and are decoded in the process that asked.
fn source_pages(
  store: store.Store,
  id: String,
  after: Int,
  upper: Int,
  pages: List(List(SourceRow)),
) -> Result(List(List(SourceRow)), String) {
  let page =
    store.snapshot(store, fn(db) {
      store.rows(
        db,
        "SELECT seq,payload,timestamp,provider,thought_ms,phase,stamped FROM transcript WHERE session=? AND seq>? AND seq<=? ORDER BY seq LIMIT ?",
        [
          sqlight.text(id),
          sqlight.int(after),
          sqlight.int(upper),
          sqlight.int(load_page_rows),
        ],
        codec.source_row(),
      )
    })
  // New rows may land between pages; the captured upper bound keeps one view.
  use rows <- result.try(page)
  case list.last(rows) {
    Error(_) -> Ok(pages)
    Ok(row) ->
      case list.length(rows) == load_page_rows {
        True -> source_pages(store, id, row.0, upper, [rows, ..pages])
        False -> Ok([rows, ..pages])
      }
  }
}

/// The entries with each image fit applied to every row before it, so a
/// history read up to any row is what the model was sent at that point.
fn fitted(rows: List(LoadedRow)) -> List(transcript.SourcedEntry) {
  let #(entries, _) =
    list.fold(list.reverse(rows), #([], image_fit.replacements()), fn(acc, row) {
      let #(entries, replacements) = acc
      let #(sourced, fit) = row
      let entry = sourced.entry
      let sourced =
        transcript.SourcedEntry(
          ..sourced,
          entry: transcript.Entry(
            ..entry,
            input: image_fit.apply_replacements(entry.input, replacements),
          ),
        )
      let replacements = case fit {
        Ok(fit) -> image_fit.add(replacements, fit)
        Error(_) -> replacements
      }
      #([sourced, ..entries], replacements)
    })
  entries
}

/// The calls run `run_id` made that none of its rows answers, oldest first.
/// Results follow their calls, so the run's newest 200 rows hold every call
/// still open. Read on the writer: a salvage reads it in its own write, after
/// the run's commits queued before it.
pub fn unanswered_calls(
  ledger: store.Store,
  session: String,
  run_id: String,
) -> Result(List(types.ToolCall), String) {
  store.query(ledger, fn(db) {
    use rows <- result.try(store.rows(
      db,
      "SELECT payload FROM transcript WHERE session=? AND turn_id=? ORDER BY seq DESC LIMIT 200",
      [sqlight.text(session), sqlight.text(run_id)],
      decode.field(0, decode.bit_array, decode.success),
    ))
    rows
    |> list.filter_map(codec.unpack(_, unread))
    |> list.reverse
    |> tool_results.unanswered
    |> Ok
  })
}

pub type Direction {
  Before(position: Int)
  After(position: Int)
}

pub type Range {
  Range(
    snapshot: Snapshot,
    direction: Direction,
    limit: Int,
    continuation_after: Int,
  )
}

pub type TranscriptOwnership {
  TranscriptOwnership(
    position: Int,
    turn_id: Option(String),
    input_id: Option(String),
    display: Option(operations.Display),
    image_fit: Option(transcript.ImageFit),
    letter: Option(mail_value.Letter),
    kind: Option(transcript.Kind),
  )
}

pub type Continuation {
  Continuation(
    input_id: String,
    position: Int,
    display: operations.Display,
    timestamp: Option(Int),
    turn_id: Option(String),
    order: Int,
  )
}

fn continuation_decoder() -> decode.Decoder(Continuation) {
  use input_id <- decode.field(0, decode.string)
  use position <- decode.field(1, decode.int)
  use payload <- decode.field(2, decode.bit_array)
  use timestamp <- decode.field(3, decode.optional(decode.int))
  use turn_id <- decode.field(4, decode.optional(decode.string))
  use order <- decode.field(5, decode.int)
  decode.success(Continuation(
    input_id,
    position,
    operations.decode_display(payload),
    timestamp,
    turn_id,
    order,
  ))
}

/// A committed continuation remains readable after its input receipt expires.
pub fn continuation(
  ledger: store.Store,
  session: String,
  input_id: String,
) -> Result(Option(Continuation), String) {
  store.read(
    ledger,
    "SELECT operation_id,seq,payload,timestamp,turn_id,rowid FROM continuation_markers WHERE session=? AND operation_id=?",
    [sqlight.text(session), sqlight.text(input_id)],
    continuation_decoder(),
  )
  |> result.map(fn(rows) { list.first(rows) |> option.from_result })
}

pub type SourcePage {
  SourcePage(
    entries: List(transcript.SourcedEntry),
    ownership: List(TranscriptOwnership),
    shell_commands: List(shell_commands.Command),
    has_more: Bool,
    has_older: Bool,
    has_newer: Bool,
    continuations: List(Continuation),
    more_continuations: Bool,
    traces: List(#(String, json.Json)),
    tools: List(ToolAssociation),
  )
}

pub type ToolAssociation {
  ToolAssociation(
    result_position: Int,
    call_id: String,
    name: String,
    call_position: Int,
    arguments: Option(String),
    arguments_bytes: Int,
    call_index: Int,
    /// The live progress identity recorded with the result; None for rows
    /// written before it was recorded.
    progress_call_id: Option(String),
    title: Option(String),
    failed: Bool,
  )
}

fn tool_associations_in(
  db: sqlight.Connection,
  session: String,
  entries: List(transcript.SourcedEntry),
) -> Result(List(ToolAssociation), String) {
  let wanted =
    list.filter_map(entries, fn(entry) {
      case entry.entry.input {
        types.ToolOutput(call_id, _, _) -> Ok(#(entry.source.seq, call_id))
        _ -> Error(Nil)
      }
    })
  case wanted {
    [] -> Ok([])
    _ -> {
      let values = list.map(wanted, fn(_) { "(?,?)" }) |> string.join(",")
      let arguments =
        list.flat_map(wanted, fn(pair) {
          [sqlight.int(pair.0), sqlight.text(pair.1)]
        })
      use rows <- result.try(
        store.rows(
          db,
          "WITH wanted(position,call_id) AS (VALUES "
            <> values
            <> ") SELECT wanted.position,c.call_id,c.name,c.seq,c.arguments_bytes,c.call_index,CASE WHEN length(t.payload)<=8192 THEN t.payload ELSE NULL END,r.progress_call_id,r.tool_title,COALESCE(r.tool_failed,0) FROM wanted LEFT JOIN transcript r ON r.seq=wanted.position JOIN transcript_calls c ON c.session=? AND c.call_id=wanted.call_id AND c.seq=(SELECT MAX(seq) FROM transcript_calls WHERE session=c.session AND call_id=c.call_id AND seq<wanted.position) JOIN transcript t ON t.seq=c.seq ORDER BY wanted.position",
          list.append(arguments, [sqlight.text(session)]),
          {
            use result_position <- decode.field(0, decode.int)
            use call_id <- decode.field(1, decode.string)
            use name <- decode.field(2, decode.string)
            use call_position <- decode.field(3, decode.int)
            use bytes <- decode.field(4, decode.int)
            use index <- decode.field(5, decode.int)
            use payload <- decode.field(6, decode.optional(decode.bit_array))
            use progress <- decode.field(7, decode.optional(decode.string))
            use title <- decode.field(8, decode.optional(decode.string))
            use failed <- decode.field(9, decode.int)
            decode.success(#(
              result_position,
              call_id,
              name,
              call_position,
              bytes,
              index,
              payload,
              progress,
              title,
              failed != 0,
            ))
          },
        ),
      )
      list.try_map(rows, fn(row) {
        use arguments <- result.try(case row.6 {
          None -> Ok(None)
          Some(payload) -> {
            use input <- result.try(
              codec.unpack(payload, unread)
              |> result.replace_error("invalid saved tool call"),
            )
            use call <- result.try(
              events.calls(input)
              |> list.find(fn(call) { call.id == row.1 })
              |> result.replace_error("saved tool call association is invalid"),
            )
            Ok(Some(call.arguments))
          }
        })
        Ok(ToolAssociation(
          row.0,
          row.1,
          row.2,
          row.3,
          arguments,
          row.4,
          row.5,
          row.7,
          row.8,
          row.9,
        ))
      })
    }
  }
}

/// Bound packed bodies before fetching them. The first row always advances
/// pagination, even when one durable entry alone exceeds the page budget.
const history_payload_bytes = 1_048_576

fn history_prefix(rows: List(#(Int, Int)), used: Int, count: Int) -> Int {
  case rows {
    [] -> count
    [#(_, bytes), ..rest] ->
      case count == 0 || used + bytes <= history_payload_bytes {
        True -> history_prefix(rest, used + bytes, count + 1)
        False -> count
      }
  }
}

/// Read a bounded chronological page through a captured append boundary.
/// Later commits cannot leak into a reset assembled from that snapshot.
pub fn read_range(
  ledger: store.Store,
  range: Range,
) -> Result(SourcePage, String) {
  let limit = int.min(200, int.max(1, range.limit))
  let #(predicate, ordering, position) = case range.direction {
    Before(position) -> #("seq<?", "DESC", position)
    After(position) -> #("seq>?", "ASC", position)
  }
  let handle = storage.host(ledger)
  store.snapshot(ledger, fn(db) {
    let read = fn(hash) { image_store.read_in(handle, db, hash) }
    // Only integer metadata crosses the first query; large packed arguments,
    // results, and durable display bodies cannot multiply by the row limit.
    use sizes <- result.try(
      store.rows(
        db,
        "SELECT seq,length(payload)+COALESCE((SELECT length(payload) FROM submission_events WHERE session=transcript.session AND seq=transcript.seq LIMIT 1),0) FROM transcript WHERE session=? AND seq<=? AND "
          <> predicate
          <> " ORDER BY seq "
          <> ordering
          <> " LIMIT ?",
        [
          sqlight.text(range.snapshot.session),
          sqlight.int(range.snapshot.upper),
          sqlight.int(position),
          sqlight.int(limit + 1),
        ],
        {
          use seq <- decode.field(0, decode.int)
          use bytes <- decode.field(1, decode.int)
          decode.success(#(seq, bytes))
        },
      ),
    )
    let admitted = history_prefix(list.take(sizes, limit), 0, 0)
    let more_entries = list.length(sizes) > admitted
    use rows <- result.try(
      store.rows(
        db,
        "SELECT seq,payload,timestamp,provider,thought_ms,phase,stamped,turn_id,(SELECT operation_id FROM submission_events WHERE session=transcript.session AND seq=transcript.seq LIMIT 1),(SELECT payload FROM submission_events WHERE session=transcript.session AND seq=transcript.seq LIMIT 1),row_kind FROM transcript WHERE session=? AND seq<=? AND "
          <> predicate
          <> " ORDER BY seq "
          <> ordering
          <> " LIMIT ?",
        [
          sqlight.text(range.snapshot.session),
          sqlight.int(range.snapshot.upper),
          sqlight.int(position),
          sqlight.int(admitted),
        ],
        {
          use row <- decode.then(codec.source_row())
          use turn_id <- decode.field(7, decode.optional(decode.string))
          use input_id <- decode.field(8, decode.optional(decode.string))
          use display <- decode.field(9, decode.optional(decode.bit_array))
          use kind <- decode.field(10, saved_kind())
          decode.success(#(
            row,
            TranscriptOwnership(
              row.0,
              turn_id,
              input_id,
              option.map(display, operations.decode_display),
              codec.unpack_fit(row.1, read) |> option.from_result,
              None,
              kind,
            ),
          ))
        },
      ),
    )
    use letters <- result.try(mail.history_in(
      db,
      range.snapshot.session,
      list.filter_map(rows, fn(row) {
        case row.1.display {
          Some(display)
            if display.source == operations.DisplayMail
            || display.source == operations.DisplayWebhook
            || display.source == operations.DisplayEvent
          -> option.to_result(row.1.input_id, Nil)
          _ -> Error(Nil)
        }
      }),
    ))
    let rows =
      list.map(rows, fn(row) {
        let letter =
          list.find(letters, fn(letter) { Some(letter.id) == row.1.input_id })
          |> option.from_result
        #(row.0, TranscriptOwnership(..row.1, letter: letter))
      })
    let selected = rows
    let selected = case range.direction {
      Before(_) -> list.reverse(selected)
      After(_) -> selected
    }
    use entries <- result.try(
      list.try_map(selected, fn(row) {
        codec.sourced_entry(range.snapshot.session, row.0, read)
      }),
    )
    let cell_ids =
      list.filter_map(entries, fn(entry) {
        case entry.entry.input {
          types.ToolOutput(_, output, _) ->
            json.parse(
              output,
              decode.field("cell_id", decode.string, decode.success),
            )
            |> result.replace_error(Nil)
          _ -> Error(Nil)
        }
      })
      |> list.unique
    use traces <- result.try(traces_in(db, range.snapshot.session, cell_ids))
    use tools <- result.try(tool_associations_in(
      db,
      range.snapshot.session,
      entries,
    ))
    let lower = case selected, range.direction, more_entries {
      [first, ..], Before(_), True -> first.0.0
      [_, ..], Before(_), False -> 0
      [_, ..], After(position), _ -> int.max(0, position)
      [], After(position), _ -> int.max(0, position)
      [], Before(_), _ -> 0
    }
    let upper = case list.last(selected) {
      Ok(last) -> last.0.0
      Error(_) ->
        case range.direction {
          Before(position) -> int.min(range.snapshot.upper, position - 1)
          After(_) -> range.snapshot.upper
        }
    }
    use continuation_sizes <- result.try(
      store.rows(
        db,
        "SELECT rowid,length(payload) FROM continuation_markers WHERE session=? AND seq>=? AND seq<=? AND rowid>? AND rowid<=? ORDER BY rowid LIMIT 201",
        [
          sqlight.text(range.snapshot.session),
          sqlight.int(lower),
          sqlight.int(upper),
          sqlight.int(range.continuation_after),
          sqlight.int(range.snapshot.continuation_upper),
        ],
        {
          use order <- decode.field(0, decode.int)
          use bytes <- decode.field(1, decode.int)
          decode.success(#(order, bytes))
        },
      ),
    )
    let admitted_continuations =
      history_prefix(list.take(continuation_sizes, 200), 0, 0)
    use continuations <- result.try(store.rows(
      db,
      "SELECT operation_id,seq,payload,timestamp,turn_id,rowid FROM continuation_markers WHERE session=? AND seq>=? AND seq<=? AND rowid>? AND rowid<=? ORDER BY rowid LIMIT ?",
      [
        sqlight.text(range.snapshot.session),
        sqlight.int(lower),
        sqlight.int(upper),
        sqlight.int(range.continuation_after),
        sqlight.int(range.snapshot.continuation_upper),
        sqlight.int(admitted_continuations),
      ],
      continuation_decoder(),
    ))
    use directions <- result.try(case selected {
      [] -> Ok(#(False, False))
      [first, ..] -> {
        let assert Ok(last) = list.last(selected)
        store.one(
          db,
          "SELECT EXISTS(SELECT 1 FROM transcript WHERE session=? AND seq<? AND seq<=?),EXISTS(SELECT 1 FROM transcript WHERE session=? AND seq>? AND seq<=?)",
          [
            sqlight.text(range.snapshot.session),
            sqlight.int(first.0.0),
            sqlight.int(range.snapshot.upper),
            sqlight.text(range.snapshot.session),
            sqlight.int(last.0.0),
            sqlight.int(range.snapshot.upper),
          ],
          {
            use older <- decode.field(0, sqlight.decode_bool())
            use newer <- decode.field(1, sqlight.decode_bool())
            decode.success(#(older, newer))
          },
          "history navigation unavailable",
        )
      }
    })
    use shell_records <- result.try(shell_commands.history_in(
      db,
      range.snapshot.session,
      list.first(entries)
        |> result.map(fn(e) { e.source.seq })
        |> result.unwrap(0),
      list.last(entries)
        |> result.map(fn(e) { e.source.seq })
        |> result.unwrap(0),
    ))
    Ok(SourcePage(
      entries,
      list.map(selected, fn(row) { row.1 }),
      shell_records,
      more_entries,
      directions.0,
      directions.1,
      list.take(continuations, 200),
      list.length(continuation_sizes) > admitted_continuations,
      traces,
      tools,
    ))
  })
}

/// The session's newest transcript sequence, or 0 when it has none.
pub fn load(
  store: store.Store,
  id: String,
) -> Result(List(types.Input), String) {
  load_entries(store, id)
  |> result.map(fn(entries) { list.map(entries, fn(entry) { entry.input }) })
}

/// A prompt prefix a live session keeps while it is cached: the system
/// instructions and extension context blocks included in the system prompt.
pub type PinnedPrompt {
  PinnedPrompt(instructions: String, context: List(context_block.ContextBlock))
}

/// Atomically retain the old prompt prefix and append a short capability
/// notice to history. An existing pin wins across subsequent reloads.
pub fn append_capability_update(
  store: store.Store,
  id: String,
  pinned: PinnedPrompt,
  head: Int,
  update: #(types.Input, transcript.Kind),
) -> Result(Int, String) {
  let timestamp = usage.now()
  store.query(store, fn(db) {
    store.transaction(db, fn() {
      use _ <- result.try(
        store.run(
          db,
          "INSERT OR IGNORE INTO session_prompts(session,kind,instructions,context,head) VALUES(?,'pinned',?,?,?)",
          [
            sqlight.text(id),
            sqlight.text(pinned.instructions),
            sqlight.blob(context_block.pack(pinned.context)),
            sqlight.int(head),
          ],
        ),
      )
      use position <- result.try(store.one(
        db,
        "INSERT INTO transcript(session,payload,timestamp,row_class,row_kind,stamped) VALUES(?,?,?,'user',?,1) RETURNING seq",
        [
          sqlight.text(id),
          sqlight.blob(codec.pack(update.0)),
          sqlight.int(timestamp),
          sqlight.text(transcript.kind_json(update.1)),
        ],
        decode.field(0, decode.int, decode.success),
        "pinned prompt update was not committed",
      ))
      index_entry_in(db, id, position, update.0, Some(update.1))
      |> result.replace(timestamp)
    })
  })
}

/// The session's pinned prompt, if a capability change left one. A pin whose
/// context cannot be decoded is ignored, so the session uses its current prompt.
pub fn prompt_pin(
  store: store.Store,
  id: String,
) -> Result(Option(#(PinnedPrompt, Int)), String) {
  store.snapshot(store, fn(db) {
    use rows <- result.try(
      store.rows(
        db,
        "SELECT p.instructions, p.context, COALESCE(p.head, 0) FROM sessions s LEFT JOIN session_prompts p ON p.session=s.id AND p.kind='pinned' WHERE s.id=?",
        [sqlight.text(id)],
        {
          use instructions <- decode.field(0, decode.optional(decode.string))
          use context <- decode.field(1, decode.optional(decode.bit_array))
          use head <- decode.field(2, decode.int)
          decode.success(#(instructions, context, head))
        },
      ),
    )
    case rows {
      [#(Some(instructions), Some(context), head)] ->
        Ok(
          context_block.unpack(context)
          |> result.map(fn(context) {
            #(PinnedPrompt(instructions, context), head)
          })
          |> option.from_result,
        )
      [_] -> Ok(None)
      _ -> Error("session not found")
    }
  })
}

pub fn clear_prompt_pin(store: store.Store, id: String) -> Result(Nil, String) {
  store.write(
    store,
    "DELETE FROM session_prompts WHERE session=? AND kind='pinned'",
    [sqlight.text(id)],
  )
}

/// The prompt the model last knew the session by, sent or announced in a
/// capability note, and a hash of the tools offered beside it. A prompt
/// prepared afresh after a restart or an unload is compared against it.
pub fn known_prompt(
  store: store.Store,
  id: String,
) -> Result(Option(#(PinnedPrompt, String)), String) {
  use rows <- result.try(
    store.read(
      store,
      "SELECT instructions, context, tools FROM session_prompts WHERE session=? AND kind='known'",
      [sqlight.text(id)],
      {
        use instructions <- decode.field(0, decode.string)
        use context <- decode.field(1, decode.bit_array)
        use tools <- decode.field(2, decode.string)
        decode.success(#(instructions, context, tools))
      },
    ),
  )
  case rows {
    [#(instructions, context, tools)] ->
      Ok(
        context_block.unpack(context)
        |> result.map(fn(context) {
          #(PinnedPrompt(instructions, context), tools)
        })
        |> option.from_result,
      )
    _ -> Ok(None)
  }
}

/// Saves the known prompt; an unchanged one writes nothing.
pub fn remember_prompt(
  store: store.Store,
  id: String,
  prompt: PinnedPrompt,
  tools: String,
) -> Result(Nil, String) {
  store.write(
    store,
    "INSERT INTO session_prompts(session,kind,instructions,context,tools) SELECT ?,'known',?,?,? WHERE EXISTS(SELECT 1 FROM sessions WHERE id=?1) ON CONFLICT(session,kind) DO UPDATE SET instructions=excluded.instructions,context=excluded.context,tools=excluded.tools WHERE instructions IS NOT excluded.instructions OR context IS NOT excluded.context OR tools IS NOT excluded.tools",
    [
      sqlight.text(id),
      sqlight.text(prompt.instructions),
      sqlight.blob(context_block.pack(prompt.context)),
      sqlight.text(tools),
    ],
  )
}

/// How many original inputs the session's last prepared request had
/// compaction stand in for: the baseline a pin made after a restart starts at.
pub fn prepared_head(
  store: store.Store,
  id: String,
) -> Result(Option(Int), String) {
  store.read(
    store,
    "SELECT prepared_head FROM sessions WHERE id=? AND prepared_head IS NOT NULL",
    [sqlight.text(id)],
    decode.field(0, decode.int, decode.success),
  )
  |> result.map(fn(rows) { list.first(rows) |> option.from_result })
}

pub fn save_prepared_head(
  store: store.Store,
  id: String,
  head: Int,
) -> Result(Nil, String) {
  store.write(store, "UPDATE sessions SET prepared_head=? WHERE id=?", [
    sqlight.int(head),
    sqlight.text(id),
  ])
}

/// Returns the queued parent model switch for `id`, if one is stored.
pub fn pending_switch(
  store: store.Store,
  id: String,
) -> Result(Option(#(String, String, String)), String) {
  store.read(
    store,
    "SELECT pending_switch_caller,pending_switch_provider,pending_switch_model FROM sessions WHERE id=? AND pending_switch_caller IS NOT NULL AND pending_switch_provider IS NOT NULL AND pending_switch_model IS NOT NULL",
    [sqlight.text(id)],
    {
      use caller <- decode.field(0, decode.string)
      use provider <- decode.field(1, decode.string)
      use model <- decode.field(2, decode.string)
      decode.success(#(caller, provider, model))
    },
  )
  |> result.map(fn(rows) { list.first(rows) |> option.from_result })
}

/// Stores a deferred parent model switch on `id`.
pub fn save_pending_switch(
  store: store.Store,
  id: String,
  caller: String,
  provider: String,
  model: String,
) -> Result(Nil, String) {
  store.write(
    store,
    "UPDATE sessions SET pending_switch_caller=?,pending_switch_provider=?,pending_switch_model=? WHERE id=?",
    [
      sqlight.text(caller),
      sqlight.text(provider),
      sqlight.text(model),
      sqlight.text(id),
    ],
  )
}

/// Clears any stored deferred parent model switch on `id`.
pub fn clear_pending_switch(
  store: store.Store,
  id: String,
) -> Result(Nil, String) {
  store.write(
    store,
    "UPDATE sessions SET pending_switch_caller=NULL,pending_switch_provider=NULL,pending_switch_model=NULL WHERE id=?",
    [sqlight.text(id)],
  )
}

/// The entries inputs committed together become. A response's thinking time
/// goes on its first input that shows the thinking, so it is counted once.
pub fn entries(
  inputs: List(types.Input),
  timestamp: Option(Int),
  provider: Option(String),
  thought_ms: Option(Int),
) -> List(transcript.Entry) {
  response_entries(inputs, timestamp, provider, thought_ms, None)
}

/// Entries from a completed response, with provider phase overriding the fallback.
pub fn response_entries(
  inputs: List(types.Input),
  timestamp: Option(Int),
  provider: Option(String),
  thought_ms: Option(Int),
  phase: Option(String),
) -> List(transcript.Entry) {
  let #(_, entries) =
    list.map_fold(inputs, thought_ms, fn(thought_ms, input) {
      let entry = transcript.Entry(
        input,
        timestamp,
        provider,
        _,
        None,
        events.assistant_phase(input, phase),
        True,
      )
      case input {
        types.Replay(item) if thought_ms != None ->
          case events.thinking_text(item) {
            "" -> #(thought_ms, entry(None))
            _ -> #(None, entry(thought_ms))
          }
        _ -> #(thought_ms, entry(None))
      }
    })
  entries
}

/// Appends image fit rows (see transcript.ImageFit), storing each fitted
/// payload, and returns their shared daemon time.
pub fn commit_fits(
  store: store.Store,
  id: String,
  fits: List(transcript.ImageFit),
  provider: String,
) -> Result(Int, String) {
  let timestamp = usage.now()
  let handle = storage.host(store)
  store.query(store, fn(db) {
    store.transaction(db, fn() {
      list.try_each(fits, fn(fit) {
        use stored <- result.try(
          image_store.store_images(handle, db, [fit.image]),
        )
        let assert [image] = stored
        store.run(
          db,
          "INSERT INTO transcript(session,payload,timestamp,provider,row_class,stamped) VALUES(?,?,?,?,'image_fit',1)",
          [
            sqlight.text(id),
            sqlight.blob(codec.pack_fit(fit.note, fit.source, image)),
            sqlight.int(timestamp),
            sqlight.text(provider),
          ],
        )
      })
      |> result.replace(timestamp)
    })
  })
}

/// Append a user row of `kind` in the caller's configuration transaction.
pub fn append_note_in(
  db: sqlight.Connection,
  id: String,
  input: types.Input,
  kind: transcript.Kind,
  timestamp: Int,
  provider: String,
) -> Result(Nil, String) {
  use _ <- result.try(
    store.run(
      db,
      "INSERT INTO transcript(session,payload,timestamp,provider,row_class,row_kind,stamped) VALUES(?,?,?,?,'user',?,1)",
      [
        sqlight.text(id),
        sqlight.blob(codec.pack(input)),
        sqlight.int(timestamp),
        sqlight.text(provider),
        sqlight.text(transcript.kind_json(kind)),
      ],
    ),
  )
  use position <- result.try(store.one(
    db,
    "SELECT last_insert_rowid()",
    [],
    decode.field(0, decode.int, decode.success),
    "note sequence",
  ))
  index_entry_in(db, id, position, input, Some(kind))
}

/// A response started for this exact request. Only attached pending shell rows
/// whose persisted user text was in that request can change delivery state.
/// Comparing the persisted row also handles forked resource URLs and compaction.
pub fn acknowledge_shells(
  ledger: store.Store,
  session: String,
  texts: List(String),
) -> Result(List(shell_commands.Command), String) {
  case texts {
    [] -> Ok([])
    _ -> {
      let sent = set.from_list(texts)
      store.query(ledger, fn(db) {
        store.transaction(db, fn() {
          use pending <- result.try(
            store.rows(
              db,
              "SELECT c.id,t.payload FROM shell_commands c JOIN transcript t ON t.seq=c.history_seq AND t.session=c.session WHERE c.session=? AND c.delivery='pending' AND c.history_seq>0 AND c.status!='running'",
              [sqlight.text(session)],
              {
                use id <- decode.field(0, decode.string)
                use payload <- decode.field(1, decode.bit_array)
                decode.success(#(id, payload))
              },
            ),
          )
          pending
          |> list.filter_map(fn(row) {
            case codec.unpack(row.1, unread) {
              Ok(types.User(text)) ->
                case set.contains(sent, text) {
                  True -> Ok(row.0)
                  False -> Error(Nil)
                }
              _ -> Error(Nil)
            }
          })
          |> list.try_map(fn(id) {
            shell_commands.mark_delivered_in(db, session, id)
          })
        })
      })
    }
  }
}

/// The receipts of the session's attached shell commands that no response has
/// started for: each as a request carries it, and as the transcript stores it.
pub fn pending_shell_receipts(
  ledger: store.Store,
  session: String,
) -> Result(List(#(String, String)), String) {
  use rows <- result.map(
    store.read(
      ledger,
      "SELECT t.payload,t.timestamp,t.stamped FROM shell_commands c JOIN transcript t ON t.seq=c.history_seq AND t.session=c.session WHERE c.session=? AND c.delivery='pending' AND c.history_seq>0 AND c.status!='running'",
      [sqlight.text(session)],
      {
        use payload <- decode.field(0, decode.bit_array)
        use timestamp <- decode.field(1, decode.optional(decode.int))
        use stamped <- decode.field(2, sqlight.decode_bool())
        decode.success(#(payload, timestamp, stamped))
      },
    ),
  )
  list.filter_map(rows, fn(row) {
    case codec.unpack(row.0, unread) {
      Ok(types.User(text) as stored) -> {
        let at = case row.2 {
          True -> row.1
          False -> None
        }
        case transcript.stamp(stored, at) {
          types.User(sent) -> Ok(#(sent, text))
          _ -> Error(Nil)
        }
      }
      _ -> Error(Nil)
    }
  })
}

/// A note waiting in the inbox to be attached (row `id`) is written into the
/// transcript while the session rests; the row's delivery commits with it.
/// Answers the note's timestamp.
pub fn commit_note(
  ledger: store.Store,
  session: String,
  id: String,
  text: String,
  kind: transcript.Kind,
  provider: String,
) -> Result(Int, String) {
  let timestamp = usage.now()
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use _ <- result.try(mail.receive(db, session, [id]))
      append_note_in(db, session, types.User(text), kind, timestamp, provider)
      |> result.replace(timestamp)
    })
  })
}

/// A human command's receipt waiting in the inbox (its row id is the
/// command's) becomes model-visible while the session rests. The outcome
/// reference, transcript row and the row's delivery commit together.
pub fn commit_shell(
  ledger: store.Store,
  session: String,
  id: String,
  provider: String,
) -> Result(shell_commands.Command, String) {
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use current <- result.try(shell_commands.read_in(db, session, id))
      use _ <- result.try(mail.receive(db, session, [id]))
      case current.history_seq, current.status {
        Some(_), _ -> Ok(current)
        _, shell_commands.Running -> Error("shell command is still running")
        None, _ -> {
          use _ <- result.try(append_note_in(
            db,
            session,
            types.User(shell_commands.model_text(session, current)),
            transcript.Said(None),
            usage.now(),
            provider,
          ))
          use seq <- result.try(store.one(
            db,
            "SELECT last_insert_rowid()",
            [],
            decode.field(0, decode.int, decode.success),
            "shell transcript sequence",
          ))
          use _ <- result.try(
            store.run(
              db,
              "UPDATE shell_commands SET history_seq=? WHERE session=? AND id=?",
              [
                sqlight.int(seq),
                sqlight.text(session),
                sqlight.text(current.id),
              ],
            ),
          )
          shell_commands.read_in(db, session, current.id)
        }
      }
    })
  })
}

/// Atomically appends transcript inputs and returns their shared daemon time.
/// Empty commits still update the session stage and return the operation time.
pub fn commit(
  store: store.Store,
  id: String,
  inputs: List(types.Input),
  stage: Stage,
) -> Result(Int, String) {
  commit_from(store, id, inputs, stage, None)
}

/// Appends inputs with the provider that produced or accepted them. Provider
/// provenance lets model preparation distinguish lossless replay from transfer.
pub fn commit_from(
  store: store.Store,
  id: String,
  inputs: List(types.Input),
  stage: Stage,
  provider: Option(String),
) -> Result(Int, String) {
  commit_with_letters(
    store,
    id,
    inputs,
    stage,
    provider,
    None,
    [],
    [],
    [],
    None,
    None,
    [],
    no_follow,
  )
  |> result.map(fn(committed) { committed.0 })
}

/// Appends notes (see `transcript.note_row`) as user rows and answers their
/// shared daemon time.
pub fn commit_notes(
  store: store.Store,
  id: String,
  notes: List(#(types.Input, transcript.Kind)),
  stage: Stage,
) -> Result(Int, String) {
  commit_with_letters(
    store,
    id,
    list.map(notes, fn(note) { note.0 }),
    stage,
    None,
    None,
    [],
    [],
    [],
    None,
    None,
    [],
    Follow(
      ..no_follow,
      kinds: list.index_map(notes, fn(note, offset) { #(offset, note.1) }),
    ),
  )
  |> result.map(fn(committed) { committed.0 })
}

pub type ToolIdentity {
  ToolIdentity(progress_id: String, title: Option(String), failed: Bool)
}

/// What a model response's commit also saves in its transaction: the seq of
/// its first assistant row on the provider request row that produced it, and
/// the session's latest usage. One commit, so one sync, per model response.
/// Its rows link to `request` as the call that produced them, and the rows
/// at `sent` that no call had sent before link to it as their first sender:
/// what a row costs is read from those calls' reported usage.
pub type Follow {
  Follow(
    request: Option(Int),
    usage: Option(usage.Metadata),
    phase: Option(String),
    sent: List(Int),
    /// What the user rows among the inputs are, by their offset. A user
    /// row with no entry here is what a person said.
    kinds: List(#(Int, transcript.Kind)),
  )
}

pub const no_follow = Follow(None, None, None, [], [])

/// Appends a model response's inputs; `thought_ms`, how long the model
/// thought before it, is kept on the first that shows the thinking. Answers
/// the shared daemon time and the seq of the response's first assistant row,
/// so a recorded provider call can link to the transcript row it produced;
/// tool identity instead links the result row and commits its metadata in
/// the same transaction. Other commits without assistant rows link nothing.
pub fn commit_response(
  store: store.Store,
  id: String,
  inputs: List(types.Input),
  stage: Stage,
  provider: Option(String),
  thought_ms: Option(Int),
  run_id: String,
  tool: Option(ToolIdentity),
  follow: Follow,
) -> Result(#(Int, Option(Int)), String) {
  commit_with_letters(
    store,
    id,
    inputs,
    stage,
    provider,
    thought_ms,
    [],
    [],
    [],
    Some(#(run_id, None)),
    tool,
    [],
    follow,
  )
}

/// Input consumption and turn membership commit with the model input.
pub fn commit_operations(
  ledger: store.Store,
  id: String,
  inputs: List(types.Input),
  stage: Stage,
  provider: Option(String),
  letters: List(String),
  commits: List(operations.Commit),
  shells: List(#(Int, String)),
  kinds: List(#(Int, transcript.Kind)),
  turn_id: String,
  workspace: String,
  tool_outcomes: List(#(String, Bool)),
) -> Result(Int, String) {
  commit_with_letters(
    ledger,
    id,
    inputs,
    stage,
    provider,
    None,
    letters,
    commits,
    shells,
    Some(#(turn_id, Some(workspace))),
    None,
    tool_outcomes,
    Follow(..no_follow, kinds:),
  )
  |> result.map(fn(committed) { committed.0 })
}

fn commit_with_letters(
  store: store.Store,
  id: String,
  inputs: List(types.Input),
  stage: Stage,
  provider: Option(String),
  thought_ms: Option(Int),
  letters: List(String),
  commits: List(operations.Commit),
  shells: List(#(Int, String)),
  turn: Option(#(String, Option(String))),
  tool: Option(ToolIdentity),
  tool_outcomes: List(#(String, Bool)),
  follow: Follow,
) -> Result(#(Int, Option(Int)), String) {
  let timestamp = usage.now()
  let turn_id = option.map(turn, fn(value) { value.0 })
  let read = image_store.reader(storage.host(store))
  let shell_offsets = set.from_list(list.map(shells, fn(shell) { shell.0 }))
  let titled_inputs =
    inputs
    |> list.index_map(fn(input, index) { #(input, index) })
    |> list.filter_map(fn(indexed) {
      case set.contains(shell_offsets, indexed.1) {
        True -> Error(Nil)
        False -> Ok(#(indexed.0, row_kind(indexed.0, follow.kinds, indexed.1)))
      }
    })
  store.query(store, fn(db) {
    store.transaction(db, fn() {
      use _ <- result.try(case turn {
        None -> Ok(Nil)
        Some(#(run, workspace)) ->
          operations.begin_turn_in(db, id, run, timestamp, workspace)
      })
      use _ <- result.try(mail.receive(db, id, letters))
      use previous_seq <- result.try(store.one(
        db,
        "SELECT COALESCE((SELECT seq FROM sqlite_sequence WHERE name='transcript'),0)",
        [],
        decode.field(0, decode.int, decode.success),
        "transcript boundary",
      ))
      let advances_assistant = case has_visible_assistant(inputs) {
        True -> 1
        False -> 0
      }
      // The first assistant row of the commit, so a caller that recorded the
      // provider call behind it can link to the transcript row it produced.
      use linked <- result.try(
        response_entries(
          inputs,
          Some(timestamp),
          provider,
          thought_ms,
          follow.phase,
        )
        |> list.index_map(fn(entry, offset) { #(entry, offset) })
        |> list.try_fold(None, fn(linked, indexed) {
          let #(entry, offset) = indexed
          let kind = row_kind(entry.input, follow.kinds, offset)
          use input <- result.try(images.externalize(db, entry.input, read))
          use _ <- result.try(
            store.run(
              db,
              "INSERT INTO transcript(session,payload,timestamp,provider,thought_ms,row_class,turn_id,progress_call_id,tool_title,tool_failed,phase,produced_by,row_kind,stamped) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,1)",
              [
                sqlight.text(id),
                sqlight.blob(codec.pack(input)),
                sqlight.int(timestamp),
                sqlight.nullable(sqlight.text, provider),
                sqlight.nullable(sqlight.int, entry.thought_ms),
                sqlight.text(transcript.row_class(input)),
                sqlight.nullable(sqlight.text, turn_id),
                sqlight.nullable(
                  sqlight.text,
                  option.map(tool, fn(value) { value.progress_id }),
                ),
                sqlight.nullable(
                  sqlight.text,
                  option.then(tool, fn(value) { value.title }),
                ),
                sqlight.nullable(
                  fn(failed) {
                    sqlight.int(case failed {
                      True -> 1
                      False -> 0
                    })
                  },
                  case input {
                    types.ToolOutput(call_id, _, _) ->
                      option.map(tool, fn(value) { value.failed })
                      |> option.or(
                        list.key_find(tool_outcomes, call_id)
                        |> option.from_result,
                      )
                    _ -> None
                  },
                ),
                sqlight.nullable(sqlight.text, entry.phase),
                sqlight.nullable(sqlight.int, follow.request),
                sqlight.nullable(
                  sqlight.text,
                  option.map(kind, transcript.kind_json),
                ),
              ],
            ),
          )
          use position <- result.try(store.one(
            db,
            "SELECT last_insert_rowid()",
            [],
            decode.field(0, decode.int, decode.success),
            "committed row sequence",
          ))
          use _ <- result.try(index_entry_in(db, id, position, input, kind))
          case linked, is_assistant_row(input) || tool != None {
            None, True -> Ok(Some(position))
            _, _ -> Ok(linked)
          }
        }),
      )
      use seq <- result.try(store.one(
        db,
        "SELECT COALESCE(MAX(seq),0) FROM transcript WHERE session=?",
        [sqlight.text(id)],
        decode.field(0, decode.int, decode.success),
        "committed input sequence",
      ))
      use _ <- result.try(operations.committed(
        db,
        id,
        commits,
        previous_seq + 1,
        seq,
        turn_id,
      ))
      use _ <- result.try(
        list.try_each(shells, fn(shell) {
          shell_commands.attach_in(db, id, shell.1, previous_seq + 1 + shell.0)
        }),
      )
      use _ <- result.try(settle_results_in(db, id, inputs))
      // COALESCE keeps the old title when no new user message suggests one,
      // and a title the model chose is kept whatever the person says next.
      use _ <- result.try(
        store.run(
          db,
          "UPDATE sessions SET stage=?,title=CASE WHEN title_by_model=1 THEN title ELSE COALESCE(?,title) END,activity_at=?,activity_seq=(SELECT COALESCE(MAX(activity_seq),0)+1 FROM sessions),last_assistant_at=CASE WHEN ?=1 THEN unixepoch() ELSE last_assistant_at END WHERE id=?",
          [
            sqlight.text(session_info.stage_name(stage)),
            sqlight.nullable(
              sqlight.text,
              option.map(latest_user(titled_inputs), title),
            ),
            sqlight.int(timestamp),
            sqlight.int(advances_assistant),
            sqlight.text(id),
          ],
        ),
      )
      use _ <- result.try(case follow.request, linked {
        Some(row), Some(seq) -> requests.attach_in(db, id, row, seq)
        _, _ -> Ok(Nil)
      })
      use _ <- result.try(case follow.request {
        Some(row) -> first_sent_in(db, id, row, follow.sent, turn_id)
        None -> Ok(Nil)
      })
      use _ <- result.try(case follow.usage {
        Some(metadata) -> record_usage_in(db, id, metadata)
        None -> Ok(Nil)
      })
      Ok(linked)
    })
    |> result.map(fn(linked) { #(timestamp, linked) })
  })
}

/// Links to `request` the rows it carried that no earlier call sent: the
/// stored rows at `seqs`, and the rows its own turn committed before it,
/// which the turn's loop holds without their seqs.
fn first_sent_in(
  db: sqlight.Connection,
  session: String,
  request: Int,
  seqs: List(Int),
  turn_id: Option(String),
) -> Result(Nil, String) {
  store.run(
    db,
    "UPDATE transcript SET first_sent_by=?1 WHERE session=?2 AND seq>(SELECT since FROM transcript_links) AND first_sent_by IS NULL AND produced_by IS NOT ?1 AND (seq IN (SELECT value FROM json_each(?3)) OR turn_id=?4)",
    [
      sqlight.int(request),
      sqlight.text(session),
      sqlight.text(json.to_string(json.array(seqs, json.int))),
      sqlight.nullable(sqlight.text, turn_id),
    ],
  )
}

/// The kind of the user row at `offset`: the one its committer named, else
/// what a person said. Other rows have none.
fn row_kind(
  input: types.Input,
  kinds: List(#(Int, transcript.Kind)),
  offset: Int,
) -> Option(transcript.Kind) {
  case input {
    types.User(_) | types.UserImage(_, _) ->
      list.key_find(kinds, offset)
      |> result.unwrap(transcript.Said(None))
      |> Some
    _ -> None
  }
}

fn usage_decoder() -> decode.Decoder(Option(usage.Metadata)) {
  use model <- decode.field(0, decode.optional(decode.string))
  use recorded_at <- decode.field(1, decode.optional(decode.int))
  use prompt <- decode.field(2, decode.optional(decode.int))
  use completion <- decode.field(3, decode.optional(decode.int))
  use cached <- decode.field(4, decode.optional(decode.int))
  use creation <- decode.field(5, decode.optional(decode.int))
  use write_5m <- decode.field(6, decode.optional(decode.int))
  use write_1h <- decode.field(7, decode.optional(decode.int))
  use reasoning <- decode.field(8, decode.optional(decode.int))
  use cache <- decode.field(9, decode.optional(decode.string))
  use missed <- decode.field(10, decode.optional(decode.int))
  use drifted <- decode.field(11, decode.optional(decode.int))
  let cache_loss = usage.loss_from(missed, drifted)
  // A fading that no longer parses only loses the footer's countdown.
  let cache =
    option.then(cache, fn(stored) {
      json.parse(stored, cache_fade.decoder()) |> option.from_result
    })
  case model, recorded_at, prompt, completion {
    None, None, None, None -> decode.success(None)
    Some(model), Some(recorded_at), None, None ->
      decode.success(
        Some(usage.Metadata(
          model,
          recorded_at,
          None,
          cache,
          None,
          cache_loss,
          None,
        )),
      )
    Some(model), Some(recorded_at), Some(prompt), Some(completion) ->
      decode.success(
        Some(usage.Metadata(
          model,
          recorded_at,
          Some(usage.Tokens(
            prompt,
            completion,
            cached,
            creation,
            write_5m,
            write_1h,
            reasoning,
          )),
          cache,
          None,
          cache_loss,
          None,
        )),
      )
    _, _, _, _ -> decode.failure(None, "consistent saved usage metadata")
  }
}

pub fn load_usage(
  store: store.Store,
  id: String,
) -> Result(Option(usage.Metadata), String) {
  store.snapshot(store, fn(db) {
    store.one(
      db,
      "SELECT usage_model,usage_recorded_at,usage_prompt_tokens,usage_completion_tokens,usage_cached_prompt_tokens,usage_cache_creation_tokens,usage_cache_write_5m_tokens,usage_cache_write_1h_tokens,usage_reasoning_tokens,usage_cache,usage_cache_miss_tokens,usage_cache_drift_tokens FROM sessions WHERE id=?",
      [sqlight.text(id)],
      usage_decoder(),
      "session not found",
    )
  })
}

/// The total cost of every call that the session made, as the request ledger
/// totalled it, with one total per statement. The rows are the record, and
/// `requests.record` adds each row into this total.
pub fn load_spend(
  store: store.Store,
  id: String,
) -> Result(Option(types.Cost), String) {
  store.snapshot(store, fn(db) {
    store.one(
      db,
      "SELECT usage_spent FROM sessions WHERE id=?",
      [sqlight.text(id)],
      decode.field(
        0,
        decode.then(decode.optional(decode.string), fn(stored) {
          decode.success(option.then(stored, cost.from_json))
        }),
        decode.success,
      ),
      "session not found",
    )
  })
}

pub fn clear_usage(store: store.Store, id: String) -> Result(Nil, String) {
  store.write(
    store,
    "UPDATE sessions SET usage_model=NULL,usage_recorded_at=NULL,usage_prompt_tokens=NULL,usage_completion_tokens=NULL,usage_cached_prompt_tokens=NULL,usage_cache_creation_tokens=NULL,usage_cache_write_5m_tokens=NULL,usage_cache_write_1h_tokens=NULL,usage_reasoning_tokens=NULL,usage_cache=NULL,usage_cache_miss_tokens=NULL,usage_cache_drift_tokens=NULL WHERE id=?",
    [sqlight.text(id)],
  )
}

pub fn record_usage(
  store: store.Store,
  id: String,
  metadata: usage.Metadata,
) -> Result(Nil, String) {
  store.query(store, record_usage_in(_, id, metadata))
}

fn record_usage_in(
  db: sqlight.Connection,
  id: String,
  metadata: usage.Metadata,
) -> Result(Nil, String) {
  let usage.Metadata(model, recorded_at, tokens, cache, _, cache_loss, _) =
    metadata
  let #(missed, drifted) = usage.loss_tokens(cache_loss)
  let #(prompt, completion, cached, creation, write_5m, write_1h, reasoning) = case
    tokens
  {
    Some(usage.Tokens(
      prompt,
      completion,
      cached,
      creation,
      write_5m,
      write_1h,
      reasoning,
    )) -> #(
      Some(prompt),
      Some(completion),
      cached,
      creation,
      write_5m,
      write_1h,
      reasoning,
    )
    None -> #(None, None, None, None, None, None, None)
  }
  let cache =
    option.map(cache, fn(fade) { json.to_string(cache_fade.to_json(fade)) })
  store.run(
    db,
    "UPDATE sessions SET usage_model=?,usage_recorded_at=?,usage_prompt_tokens=?,usage_completion_tokens=?,usage_cached_prompt_tokens=?,usage_cache_creation_tokens=?,usage_cache_write_5m_tokens=?,usage_cache_write_1h_tokens=?,usage_reasoning_tokens=?,usage_cache=?,usage_cache_miss_tokens=?,usage_cache_drift_tokens=? WHERE id=?",
    [
      sqlight.text(model),
      sqlight.int(recorded_at),
      sqlight.nullable(sqlight.int, prompt),
      sqlight.nullable(sqlight.int, completion),
      sqlight.nullable(sqlight.int, cached),
      sqlight.nullable(sqlight.int, creation),
      sqlight.nullable(sqlight.int, write_5m),
      sqlight.nullable(sqlight.int, write_1h),
      sqlight.nullable(sqlight.int, reasoning),
      sqlight.nullable(sqlight.text, cache),
      sqlight.nullable(sqlight.int, missed),
      sqlight.nullable(sqlight.int, drifted),
      sqlight.text(id),
    ],
  )
}

/// For rows read only for their text, inside the store (which a real reader
/// would call back into).
pub fn unread(_hash: String) -> Result(String, Nil) {
  Error(Nil)
}

/// Fork-owned observations survive deletion of the original runtime journal.
pub fn traces_in(
  db: sqlight.Connection,
  session: String,
  ids: List(String),
) -> Result(List(#(String, json.Json)), String) {
  case ids {
    [] -> Ok([])
    _ -> {
      let placeholders = list.map(ids, fn(_) { "?" }) |> string.join(",")
      use snapshots <- result.try(
        store.rows(
          db,
          "SELECT cell_id,payload FROM transcript_traces WHERE session=? AND cell_id IN ("
            <> placeholders
            <> ")",
          [sqlight.text(session), ..list.map(ids, sqlight.text)],
          {
            use id <- decode.field(0, decode.string)
            use payload <- decode.field(1, decode.string)
            decode.success(#(id, payload))
          },
        ),
      )
      use captured <- result.try(
        list.try_map(snapshots, fn(row) {
          json.parse(row.1, decode.dynamic)
          |> result.map(fn(value) { #(row.0, types.encode_value(value)) })
          |> result.replace_error("invalid saved transcript trace")
        }),
      )
      let missing =
        list.filter(ids, fn(id) { !list.any(captured, fn(row) { row.0 == id }) })
      use live <- result.try(journal.traces_in(db, missing))
      Ok(list.append(captured, live))
    }
  }
}
