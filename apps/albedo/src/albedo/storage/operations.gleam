//// Durable admissions. A waiting input is an inbox row (`mail`) whose id is
//// also its receipt's; the two share a transaction. Receipts deliberately
//// have no session foreign key and survive deletion.

import albedo/refusal.{type Refusal}
import albedo/usage/usage
import albedo_sdk/http_api
import albedo_sdk/store
import albedo_web/etag
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import sqlight

/// Loads this module, whose code names the constructors a submission's attached
/// files hold: loading it creates their atoms, which a safe `binary_to_term` of
/// a persisted term needs (robot-docs/migrations.md, "Persisted terms"). A
/// decoder calls it before decoding, so a rename breaks the build instead of
/// the decode.
pub fn preload() -> Nil {
  Nil
}

/// Hash the canonical submitted descriptor, preserving retained fingerprints.
/// It is the same quoted SHA-256 that `etag.strong` produces.
pub fn fingerprint(encoded: String) -> String {
  etag.strong(encoded)
}

/// Canonical message descriptor shared by direct inputs and child creation.
pub fn message_intent(
  text: String,
  pastes: List(String),
  images: List(json.Json),
) -> json.Json {
  json.object([
    #("kind", json.string("message")),
    #("text", json.string(text)),
    #("pastes", json.array(pastes, json.string)),
    #("images", json.preprocessed_array(images)),
  ])
}

pub const retention_ms = 604_800_000

pub const schema =
  "CREATE TABLE IF NOT EXISTS operations(id TEXT PRIMARY KEY,fingerprint TEXT NOT NULL,kind TEXT NOT NULL,target TEXT NOT NULL,status TEXT NOT NULL CHECK(status IN ('accepted','rejected')),http_status INTEGER NOT NULL,response TEXT NOT NULL,created_at INTEGER NOT NULL,terminal_at INTEGER,delivery TEXT CHECK(delivery IN ('pending','committed','cancelled')),blocking_reason TEXT,committed_seq INTEGER); CREATE INDEX IF NOT EXISTS operations_expiry ON operations(terminal_at) WHERE terminal_at IS NOT NULL; CREATE INDEX IF NOT EXISTS operations_compactions_active ON operations(target) WHERE kind='compaction' AND terminal_at IS NULL; CREATE TABLE IF NOT EXISTS pending_inputs(seq INTEGER PRIMARY KEY AUTOINCREMENT,operation_id TEXT NOT NULL UNIQUE REFERENCES operations(id),session TEXT NOT NULL REFERENCES sessions(id),payload BLOB NOT NULL,accepted_at INTEGER NOT NULL); CREATE INDEX IF NOT EXISTS pending_inputs_session ON pending_inputs(session,seq); CREATE TABLE IF NOT EXISTS submission_events(session TEXT NOT NULL REFERENCES sessions(id),seq INTEGER NOT NULL,operation_id TEXT NOT NULL,payload BLOB NOT NULL,UNIQUE(session,operation_id)); CREATE INDEX IF NOT EXISTS submission_events_session ON submission_events(session,seq); CREATE TABLE IF NOT EXISTS continuation_markers(operation_id TEXT NOT NULL,session TEXT NOT NULL REFERENCES sessions(id),seq INTEGER NOT NULL,payload BLOB NOT NULL,UNIQUE(session,operation_id)); CREATE INDEX IF NOT EXISTS continuation_markers_session ON continuation_markers(session,seq);"

/// What an operation asks of its target.
pub type Kind {
  Create
  Message
  Continue
  Skill
  Command
  AcpPrompt
  /// A kind an older release recorded, kept so its receipt still reads.
  Recorded(String)
}

/// The spelling of `kind` in storage and on the wire.
pub fn kind_name(kind: Kind) -> String {
  case kind {
    Create -> "create"
    Message -> "message"
    Continue -> "continue"
    Skill -> "skill"
    Command -> "command"
    AcpPrompt -> "acp_prompt"
    Recorded(name) -> name
  }
}

fn kind_decoder() -> decode.Decoder(Kind) {
  use name <- decode.map(decode.string)
  case name {
    "create" -> Create
    // Messages were recorded as "user" before inputs had kinds of their own.
    "message" | "user" -> Message
    "continue" -> Continue
    "skill" -> Skill
    "command" -> Command
    "acp_prompt" -> AcpPrompt
    other -> Recorded(other)
  }
}

/// Whether the daemon took the operation.
pub type Status {
  Accepted
  Rejected
}

pub fn status_name(status: Status) -> String {
  case status {
    Accepted -> "accepted"
    Rejected -> "rejected"
  }
}

fn status_decoder() -> decode.Decoder(Status) {
  use name <- decode.then(decode.string)
  case name {
    "accepted" -> decode.success(Accepted)
    "rejected" -> decode.success(Rejected)
    _ -> decode.failure(Rejected, "operation status")
  }
}

/// Where an accepted input stands: waiting in the inbox, taken by a turn, or
/// cancelled before one took it.
pub type Delivery {
  Awaiting
  Committed
  Cancelled
}

pub fn delivery_name(delivery: Delivery) -> String {
  case delivery {
    Awaiting -> "pending"
    Committed -> "committed"
    Cancelled -> "cancelled"
  }
}

fn delivery_decoder() -> decode.Decoder(Delivery) {
  use name <- decode.then(decode.string)
  case name {
    "pending" -> decode.success(Awaiting)
    "committed" -> decode.success(Committed)
    "cancelled" -> decode.success(Cancelled)
    _ -> decode.failure(Awaiting, "operation delivery")
  }
}

/// How a turn that took inputs stands.
pub type TurnState {
  Running
  Completed
  Interrupted
  Failed
  Abandoned
}

pub fn turn_state_name(state: TurnState) -> String {
  case state {
    Running -> "running"
    Completed -> "completed"
    Interrupted -> "interrupted"
    Failed -> "failed"
    Abandoned -> "abandoned"
  }
}

fn turn_state_decoder() -> decode.Decoder(TurnState) {
  use name <- decode.then(decode.string)
  case name {
    "running" -> decode.success(Running)
    "completed" -> decode.success(Completed)
    "interrupted" -> decode.success(Interrupted)
    "failed" -> decode.success(Failed)
    "abandoned" -> decode.success(Abandoned)
    _ -> decode.failure(Failed, "turn state")
  }
}

pub type Request {
  Request(
    id: String,
    fingerprint: String,
    kind: Kind,
    target: String,
    client_id: Option(String),
  )
}

pub type Receipt {
  Receipt(
    operation: Request,
    status: Status,
    http_status: Int,
    response: String,
    created_at: Int,
    delivery: Option(Delivery),
    blocking_reason: Option(String),
    committed_seq: Option(Int),
    rejection: Option(Rejection),
  )
}

pub type Rejection {
  Rejection(status: Int, code: String, detail: String)
}

pub type Pending {
  Pending(
    id: String,
    session: String,
    payload: BitArray,
    accepted_at: Int,
    acceptance_order: Int,
    kind: Kind,
    blocking_reason: Option(String),
    client_id: Option(String),
  )
}

pub type TurnOutcome {
  TurnOutcome(
    id: String,
    state: TurnState,
    started_at: Int,
    ended_at: Option(Int),
  )
}

pub type InputOutcome {
  InputOutcome(
    receipt: Receipt,
    acceptance_order: Int,
    turn: Option(TurnOutcome),
  )
}

/// These facts share the transcript connection and remain independent of
/// session rows, so deleting a session does not erase retained input decisions.
pub fn initialise(db: sqlight.Connection) -> Result(Nil, String) {
  use _ <- result.try(
    store.add_columns(db, "operations", [
      #("acceptance_order", "INTEGER"),
      #("turn_id", "TEXT"),
      #("client_id", "TEXT"),
      #("rejection_code", "TEXT"),
      #("rejection_detail", "TEXT"),
    ]),
  )
  use _ <- result.try(
    store.add_columns(db, "continuation_markers", [
      #("timestamp", "INTEGER"),
      #("turn_id", "TEXT"),
    ]),
  )
  use _ <- result.try(scope_display_metadata(db))
  use _ <- result.try(store.exec(
    db,
    "CREATE TABLE IF NOT EXISTS input_turns(id TEXT PRIMARY KEY,session TEXT NOT NULL,state TEXT NOT NULL CHECK(state IN ('running','completed','interrupted','failed','abandoned')),started_at INTEGER NOT NULL,ended_at INTEGER); CREATE INDEX IF NOT EXISTS input_turns_session ON input_turns(session); CREATE INDEX IF NOT EXISTS input_turns_expiry ON input_turns(ended_at) WHERE ended_at IS NOT NULL; CREATE INDEX IF NOT EXISTS operations_turn ON operations(turn_id) WHERE turn_id IS NOT NULL;",
  ))
  // Pending rows retained their original admission ordering before protocol 3.
  use _ <- result.try(store.exec(
    db,
    "UPDATE operations SET acceptance_order=(SELECT seq FROM pending_inputs WHERE operation_id=operations.id) WHERE acceptance_order IS NULL AND id IN (SELECT operation_id FROM pending_inputs); UPDATE sessions SET input_order=latest.acceptance_order FROM (SELECT target,MAX(acceptance_order) AS acceptance_order FROM operations GROUP BY target) AS latest WHERE latest.target=sessions.id AND sessions.input_order<latest.acceptance_order;",
  ))
  Ok(Nil)
}

// Forks retain the original immutable input identity in their own historical
// metadata. Receipt and pending-input admission identity remains global.
fn scope_display_metadata(db: sqlight.Connection) -> Result(Nil, String) {
  store.transaction(db, fn() {
    list.try_each(
      [
        #(
          "submission_events",
          "session,seq,operation_id,payload",
          "session TEXT NOT NULL REFERENCES sessions(id),seq INTEGER NOT NULL,operation_id TEXT NOT NULL,payload BLOB NOT NULL,UNIQUE(session,operation_id)",
        ),
        #(
          "continuation_markers",
          "operation_id,session,seq,payload,timestamp,turn_id",
          "operation_id TEXT NOT NULL,session TEXT NOT NULL REFERENCES sessions(id),seq INTEGER NOT NULL,payload BLOB NOT NULL,timestamp INTEGER,turn_id TEXT,UNIQUE(session,operation_id)",
        ),
      ],
      fn(metadata) {
        use global <- result.try(store.one(
          db,
          "SELECT EXISTS(SELECT 1 FROM pragma_index_list(?) i JOIN pragma_index_info(i.name) p WHERE i.[unique]=1 GROUP BY i.name HAVING COUNT(*)=1 AND MIN(p.name)='operation_id')",
          [sqlight.text(metadata.0)],
          decode.field(0, decode.int, decode.success),
          "input metadata schema unavailable",
        ))
        case global {
          0 -> Ok(Nil)
          _ ->
            store.exec(
              db,
              "CREATE TABLE "
                <> metadata.0
                <> "_scoped("
                <> metadata.2
                <> "); INSERT INTO "
                <> metadata.0
                <> "_scoped(rowid,"
                <> metadata.1
                <> ") SELECT rowid,"
                <> metadata.1
                <> " FROM "
                <> metadata.0
                <> "; DROP TABLE "
                <> metadata.0
                <> "; ALTER TABLE "
                <> metadata.0
                <> "_scoped RENAME TO "
                <> metadata.0
                <> "; CREATE INDEX "
                <> metadata.0
                <> "_session ON "
                <> metadata.0
                <> "(session,seq);",
            )
        }
      },
    )
  })
}

pub fn input_outcome(
  ledger: store.Store,
  id: String,
) -> Result(Option(InputOutcome), String) {
  store.snapshot(ledger, fn(db) {
    use receipt <- result.try(lookup_in(db, id))
    case receipt {
      None -> Ok(None)
      Some(receipt) -> {
        use order <- result.try(store.one(
          db,
          "SELECT COALESCE(acceptance_order,0) FROM operations WHERE id=?",
          [sqlight.text(id)],
          decode.field(0, decode.int, decode.success),
          "input decision disappeared",
        ))
        use turns <- result.try(
          store.rows(
            db,
            "SELECT t.id,t.state,t.started_at,t.ended_at FROM input_turns t JOIN operations o ON o.turn_id=t.id WHERE o.id=?",
            [sqlight.text(id)],
            {
              use id <- decode.field(0, decode.string)
              use state <- decode.field(1, turn_state_decoder())
              use started <- decode.field(2, decode.int)
              use ended <- decode.field(3, decode.optional(decode.int))
              decode.success(TurnOutcome(id, state, started, ended))
            },
          ),
        )
        Ok(
          Some(InputOutcome(
            receipt,
            order,
            list.first(turns) |> option.from_result,
          )),
        )
      }
    }
  })
}

/// Original upload metadata; the transcript and image store own its content.
pub type ImageMetadata {
  ImageMetadata(mime_type: String, width: Int, height: Int, bytes: Int)
}

/// An attached file as people see it: never its saved path or bytes.
pub type FileMetadata {
  FileMetadata(name: String, bytes: Int)
}

pub type DisplaySource {
  DisplayChat
  DisplayJob
  DisplayMail
  DisplayWebhook
  DisplayEvent
  DisplayNote(origin: String)
  DisplayShell
  DisplayContinue
  DisplayAcp
}

pub fn display_source_name(source: DisplaySource) -> String {
  case source {
    DisplayChat -> "chat"
    DisplayJob -> "job"
    DisplayMail -> "mail"
    DisplayWebhook -> "webhook"
    DisplayEvent -> "event"
    DisplayNote(origin) -> origin
    DisplayShell -> "shell"
    DisplayContinue -> "continue"
    DisplayAcp -> "acp"
  }
}

fn display_source(text: String) -> DisplaySource {
  case text {
    "chat" -> DisplayChat
    "job" -> DisplayJob
    "mail" -> DisplayMail
    "webhook" -> DisplayWebhook
    "event" -> DisplayEvent
    "shell" -> DisplayShell
    "continue" -> DisplayContinue
    "acp" -> DisplayAcp
    origin -> DisplayNote(origin)
  }
}

pub type Display {
  Display(
    text: String,
    source: DisplaySource,
    client_id: String,
    operation_id: Option(String),
    images: List(ImageMetadata),
    title_text: Option(String),
    files: List(FileMetadata),
  )
}

/// The transcript offset is absent for continuations, which append no row.
pub type Commit {
  Commit(id: String, offset: Option(Int), display: Display)
}

fn encode_display(display: Display) -> BitArray {
  term_to_binary(#(
    atom.create("display"),
    display.text,
    display_source_name(display.source),
    display.client_id,
    display.operation_id,
    display.images,
    display.title_text,
    display.files,
  ))
}

@external(erlang, "erlang", "term_to_binary")
fn term_to_binary(value: a) -> BitArray

/// Decode a stored display, crashing on one that is not a display. Displays
/// saved before messages held several images carry an option. Those saved
/// before title text or attached files lack the field.
///
/// A safe decode refuses an atom nobody created yet. This module constructs
/// every record tag a display holds, so the tags exist once it is loaded.
pub fn decode_display(payload: BitArray) -> Display {
  let assert Ok(display) =
    decode.run(binary_to_term(payload, [Safe]), saved_display())
  display
}

fn saved_display() -> decode.Decoder(Display) {
  use tag <- decode.field(0, atom.decoder())
  use text <- decode.field(1, decode.string)
  use source <- decode.field(2, decode.string)
  use client_id <- decode.field(3, decode.string)
  use operation_id <- decode.field(4, saved_option(decode.string))
  use images <- decode.field(5, saved_images())
  use title_text <- decode.optional_field(6, None, saved_option(decode.string))
  use files <- decode.optional_field(7, [], decode.list(saved_file()))
  let display =
    Display(
      text,
      display_source(source),
      client_id,
      operation_id,
      images,
      title_text,
      files,
    )
  case tag == atom.create("display") {
    True -> decode.success(display)
    False -> decode.failure(display, "Display")
  }
}

/// One image as a list, from before messages held several, or the list.
fn saved_images() -> decode.Decoder(List(ImageMetadata)) {
  decode.one_of(decode.list(saved_image()), [
    saved_option(saved_image())
    |> decode.map(fn(image) { option.values([image]) }),
  ])
}

fn saved_image() -> decode.Decoder(ImageMetadata) {
  use tag <- decode.field(0, atom.decoder())
  use mime_type <- decode.field(1, decode.string)
  use width <- decode.field(2, decode.int)
  use height <- decode.field(3, decode.int)
  use bytes <- decode.field(4, decode.int)
  let image = ImageMetadata(mime_type, width, height, bytes)
  case tag == atom.create("image_metadata") {
    True -> decode.success(image)
    False -> decode.failure(image, "ImageMetadata")
  }
}

fn saved_file() -> decode.Decoder(FileMetadata) {
  use tag <- decode.field(0, atom.decoder())
  use name <- decode.field(1, decode.string)
  use bytes <- decode.field(2, decode.int)
  let file = FileMetadata(name, bytes)
  case tag == atom.create("file_metadata") {
    True -> decode.success(file)
    False -> decode.failure(file, "FileMetadata")
  }
}

/// An `Option` as Erlang stores it: `none` or `{some, Value}`.
fn saved_option(inner: decode.Decoder(a)) -> decode.Decoder(Option(a)) {
  let none = {
    use value <- decode.then(atom.decoder())
    case value == atom.create("none") {
      True -> decode.success(None)
      False -> decode.failure(None, "None")
    }
  }
  let some = {
    use tag <- decode.field(0, atom.decoder())
    use value <- decode.field(1, inner)
    case tag == atom.create("some") {
      True -> decode.success(Some(value))
      False -> decode.failure(Some(value), "Some")
    }
  }
  decode.one_of(none, [some])
}

/// The `safe` option of `binary_to_term`.
type DecodeOption {
  Safe
}

@external(erlang, "erlang", "binary_to_term")
fn binary_to_term(payload: BitArray, options: List(DecodeOption)) -> Dynamic

fn receipt_decoder() -> decode.Decoder(Receipt) {
  use id <- decode.field(0, decode.string)
  use fingerprint <- decode.field(1, decode.string)
  use kind <- decode.field(2, kind_decoder())
  use target <- decode.field(3, decode.string)
  use status <- decode.field(4, status_decoder())
  use http_status <- decode.field(5, decode.int)
  use response <- decode.field(6, decode.string)
  use created_at <- decode.field(7, decode.int)
  use delivery <- decode.field(8, decode.optional(delivery_decoder()))
  use blocking <- decode.field(9, decode.optional(decode.string))
  use committed_seq <- decode.field(10, decode.optional(decode.int))
  use client_id <- decode.field(11, decode.optional(decode.string))
  use rejection_code <- decode.field(12, decode.optional(decode.string))
  use rejection_detail <- decode.field(13, decode.optional(decode.string))
  decode.success(
    Receipt(
      Request(id, fingerprint, kind, target, client_id),
      status,
      http_status,
      response,
      created_at,
      delivery,
      blocking,
      committed_seq,
      case rejection_code, rejection_detail {
        Some(code), Some(detail) -> Some(Rejection(http_status, code, detail))
        _, _ -> None
      },
    ),
  )
}

pub fn lookup(
  ledger: store.Store,
  id: String,
) -> Result(Option(Receipt), String) {
  store.snapshot(ledger, lookup_in(_, id))
}

pub fn lookup_in(
  db: sqlight.Connection,
  id: String,
) -> Result(Option(Receipt), String) {
  use rows <- result.try(store.rows(
    db,
    "SELECT id,fingerprint,kind,target,status,http_status,response,created_at,delivery,blocking_reason,committed_seq,client_id,rejection_code,rejection_detail FROM operations WHERE id=?",
    [sqlight.text(id)],
    receipt_decoder(),
  ))
  Ok(list.first(rows) |> option.from_result)
}

/// Existing receipts win over all mutable validation and UUID age checks.
pub fn check(
  ledger: store.Store,
  request: Request,
) -> Result(Option(Receipt), Refusal) {
  store.snapshot(ledger, check_in(_, request))
}

pub fn check_in(
  db: sqlight.Connection,
  request: Request,
) -> Result(Option(Receipt), Refusal) {
  use receipt <- result.try(refusal.storage(lookup_in(db, request.id)))
  case receipt {
    Some(receipt) -> {
      let original = receipt.operation
      let matches =
        original.id == request.id
        && original.fingerprint == request.fingerprint
        && original.kind == request.kind
        && original.target == request.target
      case matches {
        True -> Ok(Some(receipt))
        False -> Error(refusal.IdConflict)
      }
    }
    None -> validate_id(request.id, usage.now()) |> result.replace(None)
  }
}

/// Admission on the caller's transaction connection. A child and its first
/// input use this boundary so neither can commit without the other.
pub fn admit_in(
  db: sqlight.Connection,
  request: Request,
  http_status: Int,
  response: String,
  delivery: Option(Delivery),
  mutate: fn(sqlight.Connection) -> Result(Nil, Refusal),
) -> Result(Receipt, Refusal) {
  use previous <- result.try(check_in(db, request))
  case previous {
    Some(receipt) -> Ok(receipt)
    None -> {
      let now = usage.now()
      use _ <- result.try(
        insert(db, request, Accepted, http_status, response, now, delivery)
        |> refusal.storage,
      )
      use _ <- result.try(mutate(db))
      Ok(Receipt(
        request,
        Accepted,
        http_status,
        response,
        now,
        delivery,
        None,
        None,
        None,
      ))
    }
  }
}

/// Queues the admission and returns at once; `delivered` gets the receipt in
/// the store's writer once it is committed.
pub fn admit_pending_then(
  ledger: store.Store,
  request: Request,
  queue: fn(sqlight.Connection) -> Result(Nil, Refusal),
  http_status: Int,
  response: String,
  delivered: fn(Result(Receipt, Refusal)) -> Nil,
) -> Nil {
  store.query_then(
    ledger,
    fn(db) {
      store.transaction_with(db, refusal.Unavailable, fn() {
        admit_pending_in(db, request, queue, http_status, response)
      })
    },
    delivered,
  )
}

/// `queue` stores the input in the session's inbox under the request's id
/// (`inbox.insert`), after its acceptance order is taken.
pub fn admit_pending_in(
  db: sqlight.Connection,
  request: Request,
  queue: fn(sqlight.Connection) -> Result(Nil, Refusal),
  http_status: Int,
  response: String,
) -> Result(Receipt, Refusal) {
  admit_in(db, request, http_status, response, Some(Awaiting), fn(db) {
    use available <- result.try(
      store.one(
        db,
        "SELECT deletion_id IS NULL FROM sessions WHERE id=?",
        [sqlight.text(request.target)],
        decode.field(0, decode.int, decode.success),
        "session not found",
      )
      |> refusal.storage,
    )
    use _ <- result.try(case available {
      1 -> Ok(Nil)
      _ -> Error(refusal.DeletionInProgress)
    })
    use _ <- result.try(
      store.run(db, "UPDATE sessions SET input_order=input_order+1 WHERE id=?", [
        sqlight.text(request.target),
      ])
      |> refusal.storage,
    )
    use _ <- result.try(
      store.run(
        db,
        "UPDATE operations SET acceptance_order=(SELECT input_order FROM sessions WHERE id=?) WHERE id=?",
        [sqlight.text(request.target), sqlight.text(request.id)],
      )
      |> refusal.storage,
    )
    queue(db)
  })
}

pub fn reject(
  ledger: store.Store,
  request: Request,
  rejection: Rejection,
) -> Result(Receipt, Refusal) {
  store.query(ledger, reject_in(_, request, rejection))
}

/// `reject` without waiting; `delivered` gets the receipt in the store's
/// writer once it is committed.
pub fn reject_then(
  ledger: store.Store,
  request: Request,
  rejection: Rejection,
  delivered: fn(Result(Receipt, Refusal)) -> Nil,
) -> Nil {
  store.query_then(ledger, reject_in(_, request, rejection), delivered)
}

fn reject_in(
  db: sqlight.Connection,
  request: Request,
  rejection: Rejection,
) -> Result(Receipt, Refusal) {
  store.transaction_with(db, refusal.Unavailable, fn() {
    use previous <- result.try(check_in(db, request))
    case previous {
      Some(receipt) -> Ok(receipt)
      None -> {
        let now = usage.now()
        use _ <- result.try(
          insert(db, request, Rejected, rejection.status, "", now, None)
          |> refusal.storage,
        )
        use _ <- result.try(
          store.run(
            db,
            "UPDATE operations SET rejection_code=?,rejection_detail=? WHERE id=?",
            [
              sqlight.text(rejection.code),
              sqlight.text(rejection.detail),
              sqlight.text(request.id),
            ],
          )
          |> refusal.storage,
        )
        Ok(Receipt(
          request,
          Rejected,
          rejection.status,
          "",
          now,
          None,
          None,
          None,
          Some(rejection),
        ))
      }
    }
  })
}

fn insert(
  db: sqlight.Connection,
  request: Request,
  status: Status,
  http_status: Int,
  response: String,
  now: Int,
  delivery: Option(Delivery),
) -> Result(Nil, String) {
  store.run(
    db,
    "INSERT INTO operations(id,fingerprint,kind,target,status,http_status,response,created_at,terminal_at,delivery,client_id) VALUES(?,?,?,?,?,?,?,?,?,?,?)",
    [
      sqlight.text(request.id),
      sqlight.text(request.fingerprint),
      sqlight.text(kind_name(request.kind)),
      sqlight.text(request.target),
      sqlight.text(status_name(status)),
      sqlight.int(http_status),
      sqlight.text(response),
      sqlight.int(now),
      sqlight.nullable(sqlight.int, case delivery {
        Some(Awaiting) -> None
        _ -> Some(now)
      }),
      sqlight.nullable(sqlight.text, option.map(delivery, delivery_name)),
      sqlight.nullable(sqlight.text, request.client_id),
    ],
  )
}

pub fn pending(
  ledger: store.Store,
  session: String,
) -> Result(List(Pending), String) {
  store.snapshot(ledger, pending_in(_, session))
}

pub fn pending_in(
  db: sqlight.Connection,
  session: String,
) -> Result(List(Pending), String) {
  store.rows(
    db,
    "SELECT m.id,m.recipient,m.payload,m.created_at,o.acceptance_order,o.kind,o.blocking_reason,o.client_id FROM mail m JOIN operations o ON o.id=m.id WHERE m.recipient=? AND "
      <> waiting
      <> " AND m.payload IS NOT NULL AND o.delivery='pending' ORDER BY m.position,m.created_at",
    [sqlight.text(session)],
    {
      use id <- decode.field(0, decode.string)
      use session <- decode.field(1, decode.string)
      use payload <- decode.field(2, decode.bit_array)
      use accepted_at <- decode.field(3, decode.int)
      use order <- decode.field(4, decode.int)
      use kind <- decode.field(5, kind_decoder())
      use blocking <- decode.field(6, decode.optional(decode.string))
      use client_id <- decode.field(7, decode.optional(decode.string))
      decode.success(Pending(
        id,
        session,
        payload,
        accepted_at,
        order,
        kind,
        blocking,
        client_id,
      ))
    },
  )
}

pub fn block(
  ledger: store.Store,
  ids: List(String),
  reason: String,
) -> Result(Nil, String) {
  store.query(ledger, fn(db) {
    list.try_each(ids, fn(id) {
      store.run(
        db,
        "UPDATE operations SET blocking_reason=? WHERE id=? AND delivery='pending'",
        [sqlight.text(reason), sqlight.text(id)],
      )
    })
  })
}

/// the caller's transaction covers this too. it lands with the transcript write
pub fn shake_display(
  db: sqlight.Connection,
  session: String,
  seq: Int,
  dropped: List(ImageMetadata),
  markers: String,
) -> Result(Nil, String) {
  use rows <- result.try(store.rows(
    db,
    "SELECT payload FROM submission_events WHERE session=? AND seq=?",
    [sqlight.text(session), sqlight.int(seq)],
    decode.field(0, decode.bit_array, decode.success),
  ))
  list.try_each(rows, fn(payload) {
    let display = decode_display(payload)
    let images =
      list.fold(dropped, display.images, fn(images, gone) {
        let #(before, after) =
          list.split_while(images, fn(image) { image != gone })
        list.append(before, list.drop(after, 1))
      })
    store.run(
      db,
      "UPDATE submission_events SET payload=? WHERE session=? AND seq=?",
      [
        sqlight.blob(encode_display(
          Display(..display, text: display.text <> markers, images:),
        )),
        sqlight.text(session),
        sqlight.int(seq),
      ],
    )
  })
}

/// Called only within the transaction that appends these inputs.
pub fn committed(
  db: sqlight.Connection,
  session: String,
  submissions: List(Commit),
  first_seq: Int,
  last_seq: Int,
  turn_id: Option(String),
) -> Result(Nil, String) {
  list.try_each(submissions, fn(submission) {
    let Commit(id, offset, display) = submission
    case display.operation_id, offset {
      None, Some(offset) ->
        store.run(
          db,
          "INSERT INTO submission_events(session,seq,operation_id,payload) VALUES(?,?,?,?)",
          [
            sqlight.text(session),
            sqlight.int(first_seq + offset),
            sqlight.text(id),
            sqlight.blob(encode_display(display)),
          ],
        )
      _, _ ->
        commit_operation(
          db,
          session,
          id,
          offset,
          display,
          first_seq,
          last_seq,
          turn_id,
        )
    }
  })
}

fn commit_operation(
  db: sqlight.Connection,
  session: String,
  id: String,
  offset: Option(Int),
  display: Display,
  first_seq: Int,
  last_seq: Int,
  turn_id: Option(String),
) -> Result(Nil, String) {
  use accepted_at <- result.try(store.one(
    db,
    "SELECT created_at FROM mail WHERE id=? AND recipient=?",
    [sqlight.text(id), sqlight.text(session)],
    decode.field(0, decode.int, decode.success),
    "pending operation missing",
  ))
  let seq = case offset {
    Some(offset) -> first_seq + offset
    None -> last_seq
  }
  use _ <- result.try(case offset {
    Some(_) ->
      store.run(
        db,
        "INSERT INTO submission_events(session,seq,operation_id,payload) VALUES(?,?,?,?)",
        [
          sqlight.text(session),
          sqlight.int(seq),
          sqlight.text(id),
          sqlight.blob(encode_display(display)),
        ],
      )
    None ->
      store.run(
        db,
        "INSERT INTO continuation_markers(operation_id,session,seq,payload,timestamp,turn_id) VALUES(?,?,?,?,?,?)",
        [
          sqlight.text(id),
          sqlight.text(session),
          sqlight.int(seq),
          sqlight.blob(encode_display(display)),
          sqlight.int(accepted_at),
          sqlight.nullable(sqlight.text, turn_id),
        ],
      )
  })
  store.run(
    db,
    "UPDATE operations SET delivery='committed',terminal_at=NULL,committed_seq=?,turn_id=?,blocking_reason=NULL WHERE id=? AND delivery='pending'",
    [
      sqlight.int(seq),
      sqlight.nullable(sqlight.text, turn_id),
      sqlight.text(id),
    ],
  )
}

pub fn begin_turn_in(
  db: sqlight.Connection,
  session: String,
  id: String,
  now: Int,
  workspace: Option(String),
) -> Result(Nil, String) {
  // An existing run may finish or consume steering in its original workspace.
  // A new run must use the applied destination, checked in the input transaction.
  use allowed <- result.try(store.one(
    db,
    "SELECT EXISTS(SELECT 1 FROM input_turns WHERE id=? AND session=? AND state='running') OR (? IS NOT NULL AND NOT EXISTS(SELECT 1 FROM input_turns WHERE id=?) AND EXISTS(SELECT 1 FROM sessions WHERE id=? AND deletion_id IS NULL AND desired_workspace IS NULL AND cwd=?))",
    [
      sqlight.text(id),
      sqlight.text(session),
      sqlight.nullable(sqlight.text, workspace),
      sqlight.text(id),
      sqlight.text(session),
      sqlight.nullable(sqlight.text, workspace),
    ],
    decode.field(0, decode.int, decode.success),
    "turn admission unavailable",
  ))
  use _ <- result.try(case allowed {
    1 -> Ok(Nil)
    _ -> Error("workspace change must be applied before starting a turn")
  })
  store.run(
    db,
    "INSERT INTO input_turns(id,session,state,started_at) VALUES(?,?,'running',?) ON CONFLICT(id) DO NOTHING",
    [sqlight.text(id), sqlight.text(session), sqlight.int(now)],
  )
}

pub fn finish_turn_in(
  db: sqlight.Connection,
  id: String,
  state: TurnState,
  now: Int,
) -> Result(Nil, String) {
  use _ <- result.try(case state {
    Running -> Error("invalid terminal turn state")
    _ -> Ok(Nil)
  })
  use _ <- result.try(
    store.run(
      db,
      "UPDATE input_turns SET state=?,ended_at=? WHERE id=? AND state='running'",
      [
        sqlight.text(turn_state_name(state)),
        sqlight.int(now),
        sqlight.text(id),
      ],
    ),
  )
  store.run(
    db,
    "UPDATE operations SET terminal_at=(SELECT ended_at FROM input_turns WHERE id=?) WHERE turn_id=? AND delivery='committed' AND terminal_at IS NULL AND EXISTS(SELECT 1 FROM input_turns WHERE id=? AND ended_at IS NOT NULL)",
    [sqlight.text(id), sqlight.text(id), sqlight.text(id)],
  )
}

/// Startup records the lost run's outcome before another run can resume work.
pub fn abandon_unfinished(db: sqlight.Connection) -> Result(Nil, String) {
  let now = usage.now()
  use runs <- result.try(store.rows(
    db,
    "SELECT id FROM input_turns WHERE state='running'",
    [],
    decode.field(0, decode.string, decode.success),
  ))
  store.transaction(db, fn() {
    list.try_each(runs, finish_turn_in(db, _, Abandoned, now))
  })
}

/// The inputs a turn consumed, in acceptance order, with their kinds.
pub fn turn_inputs(
  ledger: store.Store,
  turn_id: String,
) -> Result(List(#(String, Kind)), String) {
  store.query(ledger, fn(db) {
    store.rows(
      db,
      "SELECT id, kind FROM operations WHERE turn_id=? ORDER BY acceptance_order",
      [sqlight.text(turn_id)],
      {
        use id <- decode.field(0, decode.string)
        use kind <- decode.field(1, kind_decoder())
        decode.success(#(id, kind))
      },
    )
  })
}

/// An inbox row still waiting for its session (`mail.waiting`).
const waiting = "m.delivered_at IS NULL AND m.dropped_at IS NULL"

/// At startup, before anything consumes input: an editor prompt that never
/// started is cancelled rather than run with nobody watching. This is the one
/// exception to waiting inputs surviving a restart.
pub fn cancel_acp_pending_in(db: sqlight.Connection) -> Result(Nil, String) {
  use ids <- result.try(store.rows(
    db,
    "SELECT m.id FROM mail m JOIN operations o ON o.id=m.id WHERE o.kind='acp_prompt' AND "
      <> waiting,
    [],
    decode.field(0, decode.string, decode.success),
  ))
  cancel_rows_in(db, ids)
}

/// Cancels every input of a person's still waiting for `session`, answering
/// their ids.
pub fn cancel(
  ledger: store.Store,
  session: String,
) -> Result(List(String), String) {
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use ids <- result.try(identified_in(db, session))
      cancel_rows_in(db, ids) |> result.replace(ids)
    })
  })
}

/// Cancels only the waiting inputs selected by submission ownership.
pub fn cancel_inputs(
  ledger: store.Store,
  session: String,
  ids: List(String),
) -> Result(Nil, String) {
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use waiting <- result.try(identified_in(db, session))
      cancel_rows_in(db, list.filter(ids, list.contains(waiting, _)))
    })
  })
}

/// Cancel the captured prefix only; later admissions belong to a newer request.
pub fn cancel_through(
  ledger: store.Store,
  session: String,
  through_order: Int,
) -> Result(List(String), String) {
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use ids <- result.try(store.rows(
        db,
        "SELECT m.id FROM mail m JOIN operations o ON o.id=m.id WHERE m.recipient=? AND "
          <> waiting
          <> " AND o.delivery='pending' AND o.acceptance_order<=? ORDER BY o.acceptance_order",
        [sqlight.text(session), sqlight.int(through_order)],
        decode.field(0, decode.string, decode.success),
      ))
      cancel_rows_in(db, ids) |> result.replace(ids)
    })
  })
}

/// Called only after the session owner and kernel have stopped.
pub fn finish_deleted_session_in(
  db: sqlight.Connection,
  session: String,
) -> Result(Nil, String) {
  use _ <- result.try(interrupt_compactions_in(db, session))
  use runs <- result.try(store.rows(
    db,
    "SELECT id FROM input_turns WHERE session=? AND state='running'",
    [sqlight.text(session)],
    decode.field(0, decode.string, decode.success),
  ))
  list.try_each(runs, finish_turn_in(db, _, Interrupted, usage.now()))
}

/// Cancel pending inputs for exactly the claimed deletion membership.
pub fn cancel_deletion_in(
  db: sqlight.Connection,
  claim: String,
) -> Result(Nil, String) {
  use ids <- result.try(store.rows(
    db,
    "SELECT m.id FROM mail m JOIN operations o ON o.id=m.id JOIN sessions s ON s.id=m.recipient WHERE s.deletion_id=? AND o.delivery='pending' AND "
      <> waiting,
    [sqlight.text(claim)],
    decode.field(0, decode.string, decode.success),
  ))
  cancel_rows_in(db, ids)
}

/// Cancel every input of a person's still waiting for `session`; letters and
/// notices in its inbox keep waiting.
pub fn cancel_in(
  db: sqlight.Connection,
  session: String,
) -> Result(Nil, String) {
  use ids <- result.try(identified_in(db, session))
  cancel_rows_in(db, ids)
}

/// The waiting inbox rows of `session` that have a pending receipt.
fn identified_in(
  db: sqlight.Connection,
  session: String,
) -> Result(List(String), String) {
  store.rows(
    db,
    "SELECT m.id FROM mail m JOIN operations o ON o.id=m.id WHERE m.recipient=? AND o.delivery='pending' AND "
      <> waiting,
    [sqlight.text(session)],
    decode.field(0, decode.string, decode.success),
  )
}

/// A cancelled input leaves the inbox the way `mail.drop_in` drops a row.
fn cancel_rows_in(
  db: sqlight.Connection,
  ids: List(String),
) -> Result(Nil, String) {
  let now = usage.now()
  list.try_each(ids, fn(id) {
    use _ <- result.try(
      store.run(
        db,
        "UPDATE operations SET delivery='cancelled',terminal_at=?,blocking_reason=NULL WHERE id=? AND delivery='pending'",
        [sqlight.int(now), sqlight.text(id)],
      ),
    )
    store.run(
      db,
      "UPDATE mail SET dropped_at=?,payload=NULL WHERE id=? AND delivered_at IS NULL AND dropped_at IS NULL",
      [sqlight.int(now), sqlight.text(id)],
    )
  })
}

/// Each call removes at most 128 terminal receipts; pending work never ages out.
pub fn prune(ledger: store.Store) -> Result(Nil, String) {
  prune_at(ledger, usage.now())
}

/// `prune` as of `now`, in milliseconds, so a test can age receipts past
/// retention without waiting a week.
pub fn prune_at(ledger: store.Store, now: Int) -> Result(Nil, String) {
  store.query(ledger, fn(db) {
    use _ <- result.try(
      store.run(
        db,
        "DELETE FROM operations WHERE id IN (SELECT id FROM operations WHERE terminal_at IS NOT NULL AND terminal_at<? ORDER BY terminal_at LIMIT 128)",
        [sqlight.int(now - retention_ms)],
      ),
    )
    store.run(
      db,
      "DELETE FROM input_turns WHERE id IN (SELECT t.id FROM input_turns t WHERE t.ended_at<? AND NOT EXISTS(SELECT 1 FROM sessions s WHERE s.id=t.session) AND NOT EXISTS(SELECT 1 FROM operations o WHERE o.turn_id=t.id) LIMIT 128)",
      [sqlight.int(now - retention_ms)],
    )
  })
}

pub fn validate_id(id: String, now: Int) -> Result(Nil, Refusal) {
  http_api.validate_id(id, now)
  |> result.map_error(fn(failure) {
    case failure {
      http_api.IdentityInvalid -> refusal.IdInvalid
      http_api.IdentityFuture -> refusal.IdFuture
      http_api.IdentityExpired -> refusal.IdExpired
    }
  })
}

/// Identified compactions use the operation identity and retention rules, but
/// never enter the input inbox. A receipt with no terminal time owns admission.
pub fn admit_compaction_in(
  db: sqlight.Connection,
  request: Request,
  response: String,
  available: fn(sqlight.Connection) -> Result(Nil, Refusal),
) -> Result(#(Receipt, Bool), Refusal) {
  store.transaction_with(db, refusal.Unavailable, fn() {
    use previous <- result.try(check_in(db, request))
    case previous {
      Some(receipt) -> Ok(#(receipt, False))
      None -> {
        use _ <- result.try(available(db))
        use active <- result.try(
          store.rows(
            db,
            "SELECT target FROM operations WHERE kind='compaction' AND terminal_at IS NULL LIMIT 64",
            [],
            decode.field(0, decode.string, decode.success),
          )
          |> refusal.storage,
        )
        use _ <- result.try(
          case
            list.length(active) >= 64 || list.contains(active, request.target)
          {
            True -> Error(refusal.Busy("compaction admission is full"))
            False -> Ok(Nil)
          },
        )
        use receipt <- result.try(
          admit_in(db, request, 202, response, None, fn(db) {
            store.run(db, "UPDATE operations SET terminal_at=NULL WHERE id=?", [
              sqlight.text(request.id),
            ])
            |> refusal.storage
          }),
        )
        Ok(#(receipt, True))
      }
    }
  })
}

pub fn finish_compaction_in(
  db: sqlight.Connection,
  id: String,
  response: String,
) -> Result(Nil, String) {
  store.run(
    db,
    "UPDATE operations SET response=?,http_status=200,terminal_at=? WHERE id=? AND kind='compaction' AND terminal_at IS NULL",
    [sqlight.text(response), sqlight.int(usage.now()), sqlight.text(id)],
  )
}

/// No compaction is replayed after losing its session owner. The result may
/// include effects committed before death; a new ID is an explicit new action.
pub fn interrupt_compactions_in(
  db: sqlight.Connection,
  session: String,
) -> Result(Nil, String) {
  use _ <- result.try(
    store.run(
      db,
      "UPDATE sessions SET stage='interrupted' WHERE id=? AND EXISTS(SELECT 1 FROM operations WHERE target=? AND kind='compaction' AND terminal_at IS NULL)",
      [sqlight.text(session), sqlight.text(session)],
    ),
  )

  store.run(
    db,
    "UPDATE operations SET response=json_set(response,'$.state','interrupted'),http_status=200,terminal_at=? WHERE target=? AND kind='compaction' AND terminal_at IS NULL",
    [sqlight.int(usage.now()), sqlight.text(session)],
  )
}

pub fn active_compaction_in(
  db: sqlight.Connection,
  session: String,
) -> Result(Bool, String) {
  store.rows(
    db,
    "SELECT id FROM operations WHERE target=? AND kind='compaction' AND terminal_at IS NULL LIMIT 1",
    [sqlight.text(session)],
    decode.field(0, decode.string, decode.success),
  )
  |> result.map(fn(rows) { !list.is_empty(rows) })
}

pub fn recover_compactions_in(db: sqlight.Connection) -> Result(Nil, String) {
  use sessions <- result.try(store.rows(
    db,
    "SELECT DISTINCT target FROM operations WHERE kind='compaction' AND terminal_at IS NULL",
    [],
    decode.field(0, decode.string, decode.success),
  ))
  list.try_each(sessions, interrupt_compactions_in(db, _))
}
