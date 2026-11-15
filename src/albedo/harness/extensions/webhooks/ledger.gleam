//// Durable hook definitions. All mutations run on the daemon store owner.

import albedo/harness/sdk/letter as mail_value

import albedo/harness/sdk/digest
import albedo/harness/sdk/ids
import albedo/harness/sdk/input
import albedo/harness/sdk/storage
import albedo/harness/sdk/webhook_address as webhook_intake
import albedo/text_scalars
import gleam/bit_array
import gleam/dynamic
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

/// The tables this extension keeps its permissions, hooks, and deliveries in.
pub const tables = ["webhook_permissions", "webhook_hooks", "webhook_deliveries"]

/// The core tables its SQL reads: a delivery's letter, the hook's session
/// and whether it moved or is importing, and the events a moved session
/// already received on the source.
pub const reads = ["mail", "sessions", "transfer_occurrences"]

pub type Actor {
  Human
  Agent(session: String)
}

pub type Hook {
  Hook(
    id: String,
    session: String,
    name: String,
    enabled: Bool,
    signature_header: String,
    signature_prefix: String,
    revision: Int,
  )
}

pub type Provisioned {
  Provisioned(hook: Hook, secret: String)
}

pub type Definition {
  Definition(name: String, enabled: Bool, header: String, prefix: String)
}

pub type Permission {
  Permission(session: String, agent_manage: Bool, revision: Int)
}

pub type Overview {
  Overview(hook: Hook, pending: Int, deferral: Option(String))
}

pub type Receipt {
  Receipt(
    id: String,
    hook: String,
    session: String,
    received_at: String,
    delivered_at: Option(String),
    attempts: Int,
    deferral: Option(String),
  )
}

pub type Error {
  Invalid(String)
  Denied
  NotFound
  Conflict
  Unauthorized
  Overloaded
  Storage(String)
  /// The hook's session moved to another daemon. `url` is where it receives
  /// deliveries there, when known; `first` for the first delivery refused.
  Gone(session: String, name: String, url: Option(String), first: Bool)
}

pub type Delivery {
  Delivery(
    id: String,
    hook: String,
    name: String,
    session: String,
    body: BitArray,
  )
}

const schema =
  "
CREATE TABLE IF NOT EXISTS webhook_permissions (
 session TEXT PRIMARY KEY REFERENCES sessions(id) ON DELETE CASCADE,
 agent_manage INTEGER NOT NULL DEFAULT 0 CHECK(agent_manage IN (0,1)),
 revision INTEGER NOT NULL DEFAULT 1
);
CREATE TABLE IF NOT EXISTS webhook_hooks (
 id TEXT PRIMARY KEY,
 session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
 name TEXT NOT NULL,
 secret TEXT NOT NULL,
 enabled INTEGER NOT NULL DEFAULT 1 CHECK(enabled IN (0,1)),
 signature_header TEXT NOT NULL DEFAULT 'x-albedo-signature',
 signature_prefix TEXT NOT NULL DEFAULT 'sha256=',
 revision INTEGER NOT NULL DEFAULT 1,
 UNIQUE(session,name)
);
CREATE INDEX IF NOT EXISTS webhook_hooks_session ON webhook_hooks(session);
CREATE TABLE IF NOT EXISTS webhook_deliveries (
 id TEXT PRIMARY KEY,
 hook TEXT NOT NULL,
 name TEXT NOT NULL,
 session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
 body BLOB NOT NULL,
 body_sha256 TEXT NOT NULL,
 event_key TEXT,
 received_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
 delivered_at TEXT,
 attempts INTEGER NOT NULL DEFAULT 0,
 last_error TEXT
);
CREATE UNIQUE INDEX IF NOT EXISTS webhook_event_key ON webhook_deliveries(hook,event_key) WHERE event_key IS NOT NULL;
CREATE INDEX IF NOT EXISTS webhook_pending ON webhook_deliveries(received_at) WHERE delivered_at IS NULL;
CREATE INDEX IF NOT EXISTS webhook_deliveries_session ON webhook_deliveries(session);
"

/// Creates or upgrades the webhook tables, after the inbox they refer to.
pub fn initialise(
  db: storage.Storage,
  inbox: input.Inbox,
) -> Result(Nil, String) {
  use _ <- result.try(inbox.initialise(storage.ledger(db)))
  storage.query(db, fn(connection) {
    use _ <- result.try(storage.exec(connection, schema))
    use _ <- result.try(
      storage.add_columns(connection, "webhook_permissions", [
        #("revision", "INTEGER NOT NULL DEFAULT 1"),
      ]),
    )
    // `moved_to` is set once the hook's session moved to another daemon: its
    // url there, or '' when it has none. `moved_noted` once a refused
    // delivery told the session.
    use _ <- result.try(
      storage.add_columns(connection, "webhook_hooks", [
        #("moved_to", "TEXT"),
        #("moved_noted", "INTEGER NOT NULL DEFAULT 0"),
      ]),
    )
    move_inbox(connection, inbox)
  })
}

/// Deliveries accepted before the daemon's mail inbox existed waited in this
/// table; each becomes the letter it would have been. Later deliveries write
/// their letter in `accept`, so they are never missing one.
fn move_inbox(
  connection: sqlight.Connection,
  inbox: input.Inbox,
) -> Result(Nil, String) {
  use waiting <- result.try(storage.rows(
    connection,
    "SELECT id,hook,name,session,body FROM webhook_deliveries d WHERE delivered_at IS NULL AND NOT EXISTS(SELECT 1 FROM mail m WHERE m.id=d.id)",
    [],
    delivery_decoder(),
  ))
  list.try_each(waiting, fn(delivery) {
    inbox.post_in(connection, posted(delivery))
    |> result.map_error(input.refused_text)
    |> result.replace(Nil)
  })
}

/// A delivery as its session reads it: a bounded preview, with the whole
/// payload a `webhooks.delivery(id)` call away. It is outside data, read once
/// the running turn ends.
fn posted(delivery: Delivery) -> input.Input {
  let preview =
    delivery.body
    |> bit_array.to_string
    |> result.map(fn(text) { text_scalars.take(text, 4000) })
    |> result.unwrap("[binary payload; read the delivery by id]")
  input.Input(
    delivery.session,
    input.Outside(delivery.name),
    mail_value.Webhook,
    preview,
    preview,
    mail_value.AfterTurn,
    input.Once(delivery.id),
  )
}

const columns =
  "id,session,name,enabled,signature_header,signature_prefix,revision"

fn decoder() -> decode.Decoder(Hook) {
  use id <- decode.field(0, decode.string)
  use session <- decode.field(1, decode.string)
  use name <- decode.field(2, decode.string)
  use enabled <- decode.field(3, decode.int)
  use header <- decode.field(4, decode.string)
  use prefix <- decode.field(5, decode.string)
  use revision <- decode.field(6, decode.int)
  decode.success(Hook(id, session, name, enabled == 1, header, prefix, revision))
}

fn query(
  db: sqlight.Connection,
  sql: String,
  args: List(sqlight.Value),
  row_decoder: decode.Decoder(a),
) -> Result(List(a), Error) {
  storage.rows(db, sql, args, row_decoder) |> result.map_error(Storage)
}

fn exec(db: sqlight.Connection, sql: String) -> Result(Nil, Error) {
  storage.exec(db, sql) |> result.map_error(Storage)
}

fn rows(
  db: sqlight.Connection,
  sql: String,
  args: List(sqlight.Value),
) -> Result(List(Hook), Error) {
  query(db, sql, args, decoder())
}

fn one(hooks: List(Hook)) -> Result(Hook, Error) {
  list.first(hooks) |> result.replace_error(NotFound)
}

fn one_or_conflict(hooks: List(a)) -> Result(a, Error) {
  list.first(hooks) |> result.replace_error(Conflict)
}

fn agent_manage(
  db: sqlight.Connection,
  session: String,
) -> Result(Bool, Error) {
  query(
    db,
    "SELECT agent_manage FROM webhook_permissions WHERE session=?",
    [sqlight.text(session)],
    decode.field(0, decode.int, decode.success),
  )
  |> result.map(fn(rows) { rows == [1] })
}

fn permitted(
  db: sqlight.Connection,
  actor: Actor,
  session: String,
) -> Result(Nil, Error) {
  case actor {
    Human -> Ok(Nil)
    Agent(owner) if owner != session -> Error(Denied)
    Agent(_) -> {
      use allowed <- result.try(agent_manage(db, session))
      case allowed {
        True -> Ok(Nil)
        False -> Error(Denied)
      }
    }
  }
}

pub fn agent_management(
  db: storage.Storage,
  session: String,
) -> Result(Bool, Error) {
  storage.snapshot(db, agent_manage(_, session))
}

/// Only the human-facing management path may grant agent self-management.
pub fn allow_agent(
  db: storage.Storage,
  session: String,
  enabled: Bool,
) -> Result(Nil, Error) {
  storage.query(db, fn(connection) {
    storage.run(
      connection,
      "INSERT INTO webhook_permissions(session,agent_manage) VALUES(?,?) ON CONFLICT(session) DO UPDATE SET agent_manage=excluded.agent_manage,revision=revision+1",
      [sqlight.text(session), sqlight.bool(enabled)],
    )
    |> result.map_error(Storage)
  })
}

/// The page shows whether a hook has accepted work still awaiting the session.
pub fn last_failure(
  db: storage.Storage,
  session: String,
  id: String,
) -> Result(Option(String), Error) {
  storage.snapshot(db, fn(connection) {
    query(
      connection,
      "SELECT m.last_error FROM webhook_deliveries d JOIN mail m ON m.id=d.id WHERE d.session=? AND d.hook=? AND m.delivered_at IS NULL AND m.dropped_at IS NULL AND m.last_error IS NOT NULL ORDER BY m.created_at DESC,m.id DESC LIMIT 1",
      [sqlight.text(session), sqlight.text(id)],
      decode.field(0, decode.string, decode.success),
    )
    |> result.map(fn(errors) { list.first(errors) |> option.from_result })
  })
}

pub fn pending_count(
  db: storage.Storage,
  session: String,
  id: String,
) -> Result(Int, Error) {
  storage.snapshot(db, fn(connection) {
    query(
      connection,
      "SELECT count(*) FROM webhook_deliveries d JOIN mail m ON m.id=d.id WHERE d.session=? AND d.hook=? AND m.delivered_at IS NULL AND m.dropped_at IS NULL",
      [sqlight.text(session), sqlight.text(id)],
      decode.field(0, decode.int, decode.success),
    )
    |> result.map(fn(counts) { list.first(counts) |> result.unwrap(0) })
  })
}

pub fn list(
  db: storage.Storage,
  actor: Actor,
  session: String,
) -> Result(List(Hook), Error) {
  storage.snapshot(db, fn(connection) {
    use _ <- result.try(permitted(connection, actor, session))
    rows(
      connection,
      "SELECT "
        <> columns
        <> " FROM webhook_hooks WHERE session=? ORDER BY name LIMIT 100",
      [sqlight.text(session)],
    )
  })
}

/// Every session's hooks, for the human's Webhooks screen.
pub fn list_all(db: storage.Storage) -> Result(List(Hook), Error) {
  storage.snapshot(
    db,
    rows(
      _,
      "SELECT " <> columns <> " FROM webhook_hooks ORDER BY session,name",
      [],
    ),
  )
}

/// A hook by id in whichever session it targets. Only the human path uses
/// this; the agent's lookups stay scoped to its own session.
pub fn find(db: storage.Storage, id: String) -> Result(Hook, Error) {
  storage.snapshot(
    db,
    rows(_, "SELECT " <> columns <> " FROM webhook_hooks WHERE id=?", [
      sqlight.text(id),
    ]),
  )
  |> result.try(one)
}

fn find_owned(
  db: sqlight.Connection,
  actor: Actor,
  session: String,
  id: String,
) -> Result(Hook, Error) {
  use _ <- result.try(permitted(db, actor, session))
  rows(
    db,
    "SELECT " <> columns <> " FROM webhook_hooks WHERE id=? AND session=?",
    [sqlight.text(id), sqlight.text(session)],
  )
  |> result.try(one)
}

fn mutate_owned(
  db: storage.Storage,
  actor: Actor,
  session: String,
  id: String,
  sql: String,
  args: List(sqlight.Value),
) -> Result(Hook, Error) {
  storage.query(db, fn(connection) {
    use _ <- result.try(find_owned(connection, actor, session, id))
    use changed <- result.try(rows(connection, sql, args))
    one_or_conflict(changed)
  })
}

pub fn get(
  db: storage.Storage,
  actor: Actor,
  session: String,
  id: String,
) -> Result(Hook, Error) {
  storage.snapshot(db, find_owned(_, actor, session, id))
}

/// `port` is the intake's bound port, read from the host's `intake_port`.
pub fn to_json(hook: Hook, port: Result(Int, Nil)) -> json.Json {
  json.object([
    #("id", json.string(hook.id)),
    #("session", json.string(hook.session)),
    #("name", json.string(hook.name)),
    #("enabled", json.bool(hook.enabled)),
    #("url", json.string(webhook_intake.delivery_path(hook.id))),
    #(
      "intakeUrl",
      json.nullable(option.from_result(port), fn(port) {
        json.string(webhook_intake.delivery_url(port, hook.id))
      }),
    ),
    #("signatureHeader", json.string(hook.signature_header)),
    #("signaturePrefix", json.string(hook.signature_prefix)),
    #("revision", json.int(hook.revision)),
  ])
}

pub fn create(
  db: storage.Storage,
  actor: Actor,
  session: String,
  name: String,
  supplied_secret: Option(String),
) -> Result(Provisioned, Error) {
  create_configured(
    db,
    actor,
    session,
    Definition(name, True, "x-albedo-signature", "sha256="),
    supplied_secret,
  )
}

pub fn create_configured(
  db: storage.Storage,
  actor: Actor,
  session: String,
  definition: Definition,
  supplied_secret: Option(String),
) -> Result(Provisioned, Error) {
  use _ <- result.try(validate_definition(definition))
  use secret <- result.try(secret_value(supplied_secret))
  storage.query(db, fn(connection) {
    use _ <- result.try(ensure_session(connection, session))
    use _ <- result.try(permitted(connection, actor, session))
    use existing <- result.try(
      rows(
        connection,
        "SELECT " <> columns <> " FROM webhook_hooks WHERE session=? AND name=?",
        [sqlight.text(session), sqlight.text(definition.name)],
      ),
    )
    case existing {
      [_, ..] -> Error(Invalid("name already used"))
      [] ->
        rows(
          connection,
          "INSERT INTO webhook_hooks(id,session,name,secret,enabled,signature_header,signature_prefix) SELECT ?,?,?,?,?,?,? WHERE (SELECT count(*) FROM webhook_hooks WHERE session=?) < 32 RETURNING "
            <> columns,
          [
            sqlight.text(new_id()),
            sqlight.text(session),
            sqlight.text(definition.name),
            sqlight.text(secret),
            sqlight.bool(definition.enabled),
            sqlight.text(string.lowercase(definition.header)),
            sqlight.text(definition.prefix),
            sqlight.text(session),
          ],
        )
        |> result.try(fn(rows) {
          case rows {
            [hook, ..] -> Ok(hook)
            [] -> Error(Invalid("session webhook limit reached"))
          }
        })
        |> result.map(Provisioned(_, secret))
    }
  })
}

fn validate_definition(definition: Definition) -> Result(Nil, Error) {
  use _ <- result.try(validate_name(definition.name))
  use _ <- result.try(validate_header(definition.header))
  validate_prefix(definition.prefix)
}

/// One caller revision guards the entire configuration edit.
pub fn patch(
  db: storage.Storage,
  actor: Actor,
  current: Hook,
  definition: Definition,
) -> Result(Hook, Error) {
  use _ <- result.try(validate_definition(definition))
  storage.query(db, fn(connection) {
    use actual <- result.try(find_owned(
      connection,
      actor,
      current.session,
      current.id,
    ))
    use _ <- result.try(case actual.revision == current.revision {
      True -> Ok(Nil)
      False -> Error(Conflict)
    })
    use duplicates <- result.try(
      rows(
        connection,
        "SELECT "
          <> columns
          <> " FROM webhook_hooks WHERE session=? AND name=? AND id<>?",
        [
          sqlight.text(current.session),
          sqlight.text(definition.name),
          sqlight.text(current.id),
        ],
      ),
    )
    use _ <- result.try(case duplicates {
      [] -> Ok(Nil)
      _ -> Error(Invalid("name already used"))
    })
    rows(
      connection,
      "UPDATE webhook_hooks SET name=?,enabled=?,signature_header=?,signature_prefix=?,revision=revision+1 WHERE id=? AND session=? AND revision=? RETURNING "
        <> columns,
      [
        sqlight.text(definition.name),
        sqlight.bool(definition.enabled),
        sqlight.text(string.lowercase(definition.header)),
        sqlight.text(definition.prefix),
        sqlight.text(current.id),
        sqlight.text(current.session),
        sqlight.int(current.revision),
      ],
    )
    |> result.try(one_or_conflict)
  })
}

fn ensure_session(
  connection: sqlight.Connection,
  session: String,
) -> Result(Nil, Error) {
  query(
    connection,
    "SELECT id FROM sessions WHERE id=?",
    [sqlight.text(session)],
    decode.field(0, decode.string, decode.success),
  )
  |> result.try(fn(rows) {
    case rows {
      [] -> Error(NotFound)
      _ -> Ok(Nil)
    }
  })
}

fn permission_on(
  connection: sqlight.Connection,
  session: String,
) -> Result(Permission, Error) {
  use _ <- result.try(ensure_session(connection, session))
  query(
    connection,
    "SELECT agent_manage,revision FROM webhook_permissions WHERE session=?",
    [sqlight.text(session)],
    {
      use enabled <- decode.field(0, decode.int)
      use revision <- decode.field(1, decode.int)
      decode.success(Permission(session, enabled == 1, revision))
    },
  )
  |> result.map(fn(rows) {
    list.first(rows) |> result.unwrap(Permission(session, False, 0))
  })
}

pub fn permission(
  db: storage.Storage,
  session: String,
) -> Result(Permission, Error) {
  storage.snapshot(db, permission_on(_, session))
}

pub fn patch_permission(
  db: storage.Storage,
  current: Permission,
  enabled: Bool,
) -> Result(Permission, Error) {
  storage.query(db, fn(connection) {
    use actual <- result.try(permission_on(connection, current.session))
    use _ <- result.try(case actual.revision == current.revision {
      True -> Ok(Nil)
      False -> Error(Conflict)
    })
    use _ <- result.try(
      storage.run(
        connection,
        "INSERT INTO webhook_permissions(session,agent_manage,revision) VALUES(?,?,1) ON CONFLICT(session) DO UPDATE SET agent_manage=excluded.agent_manage,revision=revision+1",
        [sqlight.text(current.session), sqlight.bool(enabled)],
      )
      |> result.map_error(Storage),
    )
    permission_on(connection, current.session)
  })
}

pub fn list_page(
  db: storage.Storage,
  session: Option(String),
  after: String,
  limit: Int,
) -> Result(List(Overview), Error) {
  storage.snapshot(
    db,
    query(
      _,
      "SELECT "
        <> columns
        <> ",(SELECT count(*) FROM webhook_deliveries d JOIN mail m ON m.id=d.id WHERE d.hook=webhook_hooks.id AND m.delivered_at IS NULL AND m.dropped_at IS NULL),(SELECT m.last_error FROM webhook_deliveries d JOIN mail m ON m.id=d.id WHERE d.hook=webhook_hooks.id AND m.delivered_at IS NULL AND m.dropped_at IS NULL AND m.last_error IS NOT NULL ORDER BY m.created_at DESC,m.id DESC LIMIT 1)"
        <> " FROM webhook_hooks WHERE (? IS NULL OR session=?) AND id>? ORDER BY id LIMIT ?",
      [
        sqlight.nullable(sqlight.text, session),
        sqlight.nullable(sqlight.text, session),
        sqlight.text(after),
        sqlight.int(limit),
      ],
      {
        use hook <- decode.then(decoder())
        use pending <- decode.field(7, decode.int)
        use deferral <- decode.field(8, decode.optional(decode.string))
        decode.success(Overview(hook, pending, deferral))
      },
    ),
  )
}

fn receipt_decoder() -> decode.Decoder(Receipt) {
  use id <- decode.field(0, decode.string)
  use hook <- decode.field(1, decode.string)
  use session <- decode.field(2, decode.string)
  use received <- decode.field(3, decode.string)
  use delivered <- decode.field(4, decode.optional(decode.string))
  use attempts <- decode.field(5, decode.int)
  use deferral <- decode.field(6, decode.optional(decode.string))
  decode.success(Receipt(
    id,
    hook,
    session,
    received,
    delivered,
    attempts,
    deferral,
  ))
}

const receipt_columns =
  "d.id,d.hook,d.session,d.received_at,COALESCE(strftime('%Y-%m-%dT%H:%M:%fZ',m.delivered_at/1000.0,'unixepoch'),d.delivered_at),COALESCE(m.attempts,d.attempts),COALESCE(m.last_error,d.last_error)"

/// Historical rows do not depend on the hook still existing.
pub fn receipts(
  db: storage.Storage,
  hook: String,
  state: String,
  after: String,
  limit: Int,
) -> Result(List(Receipt), Error) {
  storage.snapshot(db, query(
    _,
    "SELECT "
      <> receipt_columns
      <> " FROM webhook_deliveries d LEFT JOIN mail m ON m.id=d.id WHERE d.hook=? AND d.id>? AND (?='all' OR (?='pending' AND COALESCE(m.delivered_at,d.delivered_at) IS NULL) OR (?='delivered' AND COALESCE(m.delivered_at,d.delivered_at) IS NOT NULL)) ORDER BY d.id LIMIT ?",
    [
      sqlight.text(hook),
      sqlight.text(after),
      sqlight.text(state),
      sqlight.text(state),
      sqlight.text(state),
      sqlight.int(limit),
    ],
    receipt_decoder(),
  ))
}

pub fn receipt(
  db: storage.Storage,
  id: String,
) -> Result(#(Receipt, BitArray), Error) {
  storage.snapshot(db, fn(connection) {
    query(
      connection,
      "SELECT "
        <> receipt_columns
        <> ",d.body FROM webhook_deliveries d LEFT JOIN mail m ON m.id=d.id WHERE d.id=?",
      [sqlight.text(id)],
      {
        use receipt <- decode.then(receipt_decoder())
        use body <- decode.field(7, decode.bit_array)
        decode.success(#(receipt, body))
      },
    )
    |> result.try(fn(rows) {
      list.first(rows) |> result.replace_error(NotFound)
    })
  })
}

/// Rotation replaces the signing key at the expected revision and returns it once.
pub fn rotate(
  db: storage.Storage,
  actor: Actor,
  session: String,
  id: String,
  revision: Int,
  supplied_secret: Option(String),
) -> Result(Provisioned, Error) {
  use secret <- result.try(secret_value(supplied_secret))
  mutate_owned(
    db,
    actor,
    session,
    id,
    "UPDATE webhook_hooks SET secret=?,revision=revision+1 WHERE id=? AND session=? AND revision=? RETURNING "
      <> columns,
    [
      sqlight.text(secret),
      sqlight.text(id),
      sqlight.text(session),
      sqlight.int(revision),
    ],
  )
  |> result.map(Provisioned(_, secret))
}

fn secret_value(supplied: Option(String)) -> Result(String, Error) {
  case supplied {
    None -> Ok(new_secret())
    Some(secret) ->
      case string.byte_size(secret) >= 16 && string.byte_size(secret) <= 4096 {
        True -> Ok(secret)
        False -> Error(Invalid("secret must be 16–4096 bytes"))
      }
  }
}

pub fn configure(
  db: storage.Storage,
  actor: Actor,
  session: String,
  id: String,
  revision: Int,
  header: String,
  prefix: String,
) -> Result(Hook, Error) {
  use _ <- result.try(validate_header(header))
  use _ <- result.try(validate_prefix(prefix))
  mutate_owned(
    db,
    actor,
    session,
    id,
    "UPDATE webhook_hooks SET signature_header=?,signature_prefix=?,revision=revision+1 WHERE id=? AND session=? AND revision=? RETURNING "
      <> columns,
    [
      sqlight.text(string.lowercase(header)),
      sqlight.text(prefix),
      sqlight.text(id),
      sqlight.text(session),
      sqlight.int(revision),
    ],
  )
}

fn ascii_charset(text: String, allowed: String) -> Bool {
  text
  |> string.to_graphemes
  |> list.all(string.contains(allowed, _))
}

fn validate_ascii(
  text: String,
  allowed: String,
  error: String,
) -> Result(Nil, Error) {
  case
    string.byte_size(text) > 0
    && string.byte_size(text) <= 64
    && ascii_charset(text, allowed)
  {
    True -> Ok(Nil)
    False -> Error(Invalid(error))
  }
}

fn validate_header(header: String) -> Result(Nil, Error) {
  validate_ascii(
    header,
    "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-",
    "signature header must be 1–64 ASCII letters, digits or -",
  )
}

fn validate_prefix(prefix: String) -> Result(Nil, Error) {
  case
    string.byte_size(prefix) <= 32
    && !string.contains(prefix, "\r")
    && !string.contains(prefix, "\n")
  {
    True -> Ok(Nil)
    False ->
      Error(Invalid(
        "signature prefix must be at most 32 bytes with no newlines",
      ))
  }
}

pub fn set_enabled(
  db: storage.Storage,
  actor: Actor,
  session: String,
  id: String,
  revision: Int,
  enabled: Bool,
) -> Result(Hook, Error) {
  mutate_owned(
    db,
    actor,
    session,
    id,
    "UPDATE webhook_hooks SET enabled=?,revision=revision+1 WHERE id=? AND session=? AND revision=? RETURNING "
      <> columns,
    [
      sqlight.bool(enabled),
      sqlight.text(id),
      sqlight.text(session),
      sqlight.int(revision),
    ],
  )
}

pub fn delete(
  db: storage.Storage,
  actor: Actor,
  session: String,
  id: String,
  revision: Int,
) -> Result(Hook, Error) {
  mutate_owned(
    db,
    actor,
    session,
    id,
    "DELETE FROM webhook_hooks WHERE id=? AND session=? AND revision=? RETURNING "
      <> columns,
    [sqlight.text(id), sqlight.text(session), sqlight.int(revision)],
  )
}

/// The hooks of `sessions` that still take deliveries here.
pub fn for_sessions(
  db: storage.Storage,
  sessions: List(String),
) -> Result(List(Hook), String) {
  storage.read(
    db,
    "SELECT "
      <> columns
      <> " FROM webhook_hooks WHERE moved_to IS NULL AND session IN (SELECT value FROM json_each(?)) ORDER BY name",
    [sqlight.text(json.to_string(json.array(sessions, json.string)))],
    decoder(),
  )
}

/// Refuses the hook's deliveries from now on with 410 naming `url`, its url
/// on the daemon its session moved to ('' when it has none there).
pub fn retire(
  db: storage.Storage,
  id: String,
  url: String,
) -> Result(Nil, String) {
  storage.write(
    db,
    "UPDATE webhook_hooks SET moved_to=? WHERE id=? AND moved_to IS NULL",
    [sqlight.text(url), sqlight.text(id)],
  )
}

/// For a delivery its moved session refused: retires its hook, answering
/// the hook's name the first time, when the session should be told.
pub fn refuse_delivery(
  db: storage.Storage,
  delivery: String,
) -> Result(Option(String), String) {
  storage.query(db, storage.rows(
    _,
    "UPDATE webhook_hooks SET moved_to=coalesce(moved_to,''),moved_noted=1 WHERE moved_noted=0 AND id=(SELECT hook FROM webhook_deliveries WHERE id=?) RETURNING name",
    [sqlight.text(delivery)],
    decode.field(0, decode.string, decode.success),
  ))
  |> result.map(fn(names) { list.first(names) |> option.from_result })
}

/// Deliveries with an event id that hooks of `sessions` accepted from
/// `since_ms` on: hook, event id and delivery id.
pub fn events_since(
  db: storage.Storage,
  sessions: List(String),
  since_ms: Int,
) -> Result(List(#(String, String, String)), String) {
  storage.read(
    db,
    "SELECT hook,event_key,id FROM webhook_deliveries WHERE event_key IS NOT NULL AND session IN (SELECT value FROM json_each(?)) AND received_at>=strftime('%Y-%m-%dT%H:%M:%fZ',?,'unixepoch')",
    [
      sqlight.text(json.to_string(json.array(sessions, json.string))),
      sqlight.float(int.to_float(since_ms) /. 1000.0),
    ],
    {
      use hook <- decode.field(0, decode.string)
      use key <- decode.field(1, decode.string)
      use id <- decode.field(2, decode.string)
      decode.success(#(hook, key, id))
    },
  )
}

/// Ingress and enqueue are one serialized store operation. Never return a signing
/// key to the HTTP handler, and never acknowledge a delivery before its insert.
pub fn accept(
  db: storage.Storage,
  inbox: input.Inbox,
  id: String,
  headers: List(#(String, String)),
  body: BitArray,
  event_key: Option(String),
) -> Result(String, Error) {
  case bit_array.byte_size(body) > 65_536, invalid_event_key(event_key) {
    True, _ -> Error(Invalid("webhook body exceeds 64 KiB"))
    _, True -> Error(Invalid("event id must be 1–128 bytes with no newlines"))
    False, False ->
      storage.query(db, fn(connection) {
        let cred_decoder = {
          use session <- decode.field(0, decode.string)
          use name <- decode.field(1, decode.string)
          use secret <- decode.field(2, decode.string)
          use header <- decode.field(3, decode.string)
          use prefix <- decode.field(4, decode.string)
          use moved_to <- decode.field(5, decode.optional(decode.string))
          use noted <- decode.field(6, decode.int)
          use session_moved <- decode.field(7, decode.int)
          let moved = case moved_to, session_moved {
            Some(url), _ -> Some(#(url, noted == 1))
            None, 1 -> Some(#("", noted == 1))
            None, _ -> None
          }
          decode.success(#(session, name, secret, header, prefix, moved))
        }
        use credentials <- result.try(query(
          connection,
          "SELECT h.session,h.name,h.secret,h.signature_header,h.signature_prefix,h.moved_to,h.moved_noted,EXISTS(SELECT 1 FROM sessions s WHERE s.id=h.session AND s.moved IS NOT NULL) FROM webhook_hooks h WHERE h.id=? AND (h.enabled=1 OR h.moved_to IS NOT NULL) AND h.session NOT IN (SELECT id FROM sessions WHERE stage='importing')",
          [sqlight.text(id)],
          cred_decoder,
        ))
        use #(session, name, secret, header, prefix, moved) <- result.try(
          list.first(credentials) |> result.replace_error(NotFound),
        )
        let signature = list.key_find(headers, header) |> result.unwrap("")
        case verify(body, signature, secret, prefix), moved, event_key {
          False, _, _ -> Error(Unauthorized)
          // Refused for good: the first refusal marks the hook noted, so only
          // it tells the session.
          True, Some(#(url, noted)), _ -> {
            use _ <- result.try(
              store_run(
                connection,
                "UPDATE webhook_hooks SET moved_to=coalesce(moved_to,''),moved_noted=1 WHERE id=?",
                [sqlight.text(id)],
              ),
            )
            let url = case url {
              "" -> None
              url -> Some(url)
            }
            Error(Gone(session, name, url, !noted))
          }
          True, None, Some(key) -> {
            use earlier <- result.try(query(
              connection,
              "SELECT coalesce(detail,key) FROM transfer_occurrences WHERE kind='webhook' AND origin=? AND key=?",
              [sqlight.text(id), sqlight.text(key)],
              decode.field(0, decode.string, decode.success),
            ))
            case earlier {
              // The daemon this session moved from took it after its export.
              [delivery_id, ..] -> Ok(delivery_id)
              [] ->
                enqueue_new(
                  connection,
                  inbox,
                  id,
                  name,
                  session,
                  body,
                  event_key,
                )
            }
          }
          True, None, None ->
            enqueue_new(connection, inbox, id, name, session, body, event_key)
        }
      })
  }
}

fn store_run(
  connection: sqlight.Connection,
  sql: String,
  args: List(sqlight.Value),
) -> Result(Nil, Error) {
  storage.run(connection, sql, args) |> result.map_error(Storage)
}

fn enqueue_new(
  connection: sqlight.Connection,
  inbox: input.Inbox,
  id: String,
  name: String,
  session: String,
  body: BitArray,
  event_key: Option(String),
) -> Result(String, Error) {
  let delivery_id = new_id()
  let digest = fingerprint(body)
  use inserted <- result.try(enqueue(
    connection,
    inbox,
    Delivery(delivery_id, id, name, session, body),
    digest,
    event_key,
  ))
  case inserted, event_key {
    [delivery_id, ..], _ -> Ok(delivery_id)
    [], None -> Error(Overloaded)
    [], Some(key) -> {
      let decoder = {
        use existing_id <- decode.field(0, decode.string)
        use existing_digest <- decode.field(1, decode.string)
        decode.success(#(existing_id, existing_digest))
      }
      use found <- result.try(query(
        connection,
        "SELECT id,body_sha256 FROM webhook_deliveries WHERE hook=? AND event_key=?",
        [sqlight.text(id), sqlight.text(key)],
        decoder,
      ))
      case found {
        [#(existing, saved), ..] if saved == digest -> Ok(existing)
        [_, ..] -> Error(Conflict)
        [] -> Error(Overloaded)
      }
    }
  }
}

/// The delivery and its letter, or neither: a full inbox or a repeated event
/// id writes nothing and answers no rows.
fn enqueue(
  connection: sqlight.Connection,
  inbox: input.Inbox,
  delivery: Delivery,
  digest: String,
  event_key: Option(String),
) -> Result(List(String), Error) {
  use _ <- result.try(exec(connection, "SAVEPOINT webhook_accept"))
  let written = {
    use inserted <- result.try(query(
      connection,
      "INSERT INTO webhook_deliveries(id,hook,name,session,body,body_sha256,event_key) VALUES(?,?,?,?,?,?,?) ON CONFLICT DO NOTHING RETURNING id",
      [
        sqlight.text(delivery.id),
        sqlight.text(delivery.hook),
        sqlight.text(delivery.name),
        sqlight.text(delivery.session),
        sqlight.blob(delivery.body),
        sqlight.text(digest),
        sqlight.nullable(sqlight.text, event_key),
      ],
      decode.field(0, decode.string, decode.success),
    ))
    case inserted {
      [] -> Ok([])
      _ ->
        case inbox.post_in(connection, posted(delivery)) {
          Ok(_) -> Ok(inserted)
          Error(input.Full) -> Error(Overloaded)
          Error(input.Failed(message)) -> Error(Storage(message))
        }
    }
  }
  case written {
    Ok(rows) ->
      exec(connection, "RELEASE webhook_accept")
      |> result.replace(rows)
    Error(error) -> {
      let _ = storage.exec(connection, "ROLLBACK TO webhook_accept")
      let _ = storage.exec(connection, "RELEASE webhook_accept")
      Error(error)
    }
  }
}

fn invalid_event_key(key: Option(String)) -> Bool {
  case key {
    None -> False
    Some(value) ->
      string.byte_size(value) == 0
      || string.byte_size(value) > 128
      || string.contains(value, "\r")
      || string.contains(value, "\n")
  }
}

fn delivery_decoder() -> decode.Decoder(Delivery) {
  use id <- decode.field(0, decode.string)
  use hook <- decode.field(1, decode.string)
  use name <- decode.field(2, decode.string)
  use session <- decode.field(3, decode.string)
  use body <- decode.field(4, decode.bit_array)
  decode.success(Delivery(id, hook, name, session, body))
}

/// Reading an accepted payload is not a management operation. The target
/// session owns its inbox whether or not agent provisioning is enabled.
pub fn delivery(
  db: storage.Storage,
  session: String,
  id: String,
) -> Result(Delivery, Error) {
  storage.snapshot(db, fn(connection) {
    query(
      connection,
      "SELECT id,hook,name,session,body FROM webhook_deliveries WHERE id=? AND session=?",
      [sqlight.text(id), sqlight.text(session)],
      delivery_decoder(),
    )
    |> result.try(fn(rows) {
      list.first(rows) |> result.replace_error(NotFound)
    })
  })
}

fn validate_name(name: String) -> Result(Nil, Error) {
  validate_ascii(
    name,
    "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-",
    "name must contain 1–64 ASCII letters, digits, _ or -",
  )
}

fn fingerprint(body: BitArray) -> String {
  digest.sha256(body) |> digest.hex
}

/// Whether `signature` is `prefix` followed by exactly 64 hex characters that
/// encode the HMAC-SHA-256 of `body` under `secret`. Either hex case is
/// accepted, and the digests are compared in constant time.
pub fn verify(
  body: BitArray,
  signature: String,
  secret: String,
  prefix: String,
) -> Bool {
  case decode.run(dynamic.string(signature), decode.string) {
    Error(_) -> False
    Ok(signature) -> verify_text(body, signature, secret, prefix)
  }
}

fn verify_text(
  body: BitArray,
  signature: String,
  secret: String,
  prefix: String,
) -> Bool {
  let signature = <<signature:utf8>>
  let prefix = <<prefix:utf8>>
  let size = bit_array.byte_size(prefix)
  case signature {
    <<head:bytes-size(size), hex:bytes-size(64)>> if head == prefix ->
      case bit_array.to_string(hex) {
        Ok(hex) ->
          case bit_array.base16_decode(hex) {
            Ok(supplied) ->
              digest.secure_equal(
                supplied,
                digest.hmac_sha256(body, <<secret:utf8>>),
              )
            Error(Nil) -> False
          }
        Error(Nil) -> False
      }
    _ -> False
  }
}

fn new_id() -> String {
  ids.random_hex(16)
}

fn new_secret() -> String {
  ids.random_url(32)
}
