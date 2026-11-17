//// Durable hook definitions. All mutations run on the daemon store owner.

import albedo/harness/sdk/letter as mail_value

import albedo/harness/sdk/input
import albedo/harness/sdk/mail
import albedo/harness/sdk/session_info
import albedo/harness/sdk/sessions
import albedo/harness/sdk/storage
import albedo/harness/sdk/transfer
import albedo/harness/sdk/webhook_address as webhook_intake
import albedo_bytes/digest
import albedo_bytes/ids
import albedo_bytes/scalars
import albedo_clock
import gleam/bit_array
import gleam/bool
import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/set
import gleam/string
import sqlight

/// The tables this extension keeps its permissions, hooks, and deliveries in.
/// A delivery's letter, the hook's session, and the events a moved session
/// already received on the source are core records, read through
/// `sdk/mail`, `sdk/sessions`, and `sdk/transfer`.
pub const tables = [
  "webhook_permissions", "webhook_hooks", "webhook_deliveries",
  "webhook_upgrades",
]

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
CREATE TABLE IF NOT EXISTS webhook_upgrades (
 name TEXT PRIMARY KEY,
 done_at INTEGER NOT NULL
);
"

/// Creates or upgrades the webhook tables, after the inbox they refer to.
pub fn initialise(
  db: storage.Storage,
  inbox: input.Inbox,
) -> Result(Nil, String) {
  use _ <- result.try(inbox.initialise(db))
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
    use _ <- result.try(storage.exec(connection, indexes))
    use checked <- result.try(storage.rows(
      connection,
      "SELECT 1 FROM webhook_upgrades WHERE name='filed'",
      [],
      decode.success(Nil),
    ))
    use <- bool.guard(checked != [], Ok(Nil))
    use _ <- result.try(settle(db, connection, inbox, None))
    storage.run(
      connection,
      "INSERT INTO webhook_upgrades(name,done_at) VALUES('filed',?)",
      [sqlight.int(albedo_clock.system_ms())],
    )
  })
}

/// After the columns they name exist: an upgraded table gains them first.
/// Receipts page a hook's deliveries by id, and its deliveries from before
/// the inbox, the only ones its own `delivered_at` marks, apart.
const indexes =
  "
CREATE INDEX IF NOT EXISTS webhook_deliveries_hook ON webhook_deliveries(hook,id);
CREATE INDEX IF NOT EXISTS webhook_delivered_before ON webhook_deliveries(hook,id) WHERE delivered_at IS NOT NULL;
CREATE INDEX IF NOT EXISTS webhook_received ON webhook_deliveries(received_at,id);
CREATE INDEX IF NOT EXISTS webhook_session_received ON webhook_deliveries(session,received_at,id);
"

/// The grouping a hook's letters are filed under in the inbox
/// (`input.Filed`), which receipts page by.
fn letters_of(hook: String) -> String {
  "webhook:" <> hook
}

/// How many deliveries `settle` reads at a time.
const settle_page = 500

/// Gives each delivery of `sessions`, or every delivery for `None`, the
/// letter `accept` gives a new one: a delivery accepted before the inbox
/// existed, still waiting, becomes the letter it would have been, and a
/// letter posted before letters were filed is filed under its hook.
/// `accept` writes every later delivery's letter filed, so this runs once
/// when the daemon upgrades (`webhook_upgrades` remembers it) and for the
/// sessions an import brings, as the import goes live (`transfer.activate`).
/// It reads a page of deliveries at a time.
pub fn settle(
  db: storage.Storage,
  connection: sqlight.Connection,
  inbox: input.Inbox,
  sessions: Option(List(String)),
) -> Result(Nil, String) {
  case sessions {
    None -> settle_after(db, connection, inbox, None, #("", ""))
    Some(sessions) ->
      list.try_each(sessions, fn(session) {
        settle_after(db, connection, inbox, Some(session), #("", ""))
      })
  }
}

fn settle_after(
  db: storage.Storage,
  connection: sqlight.Connection,
  inbox: input.Inbox,
  session: Option(String),
  after: #(String, String),
) -> Result(Nil, String) {
  let #(received, id) = after
  use page <- result.try(
    storage.rows(
      connection,
      "SELECT id,hook,received_at,delivered_at IS NULL FROM webhook_deliveries WHERE "
        <> case session {
        None -> "?1 IS NULL"
        Some(_) -> "session=?1"
      }
        <> " AND (received_at,id)>(?2,?3) ORDER BY received_at,id LIMIT ?4",
      [
        sqlight.nullable(sqlight.text, session),
        sqlight.text(received),
        sqlight.text(id),
        sqlight.int(settle_page),
      ],
      {
        use id <- decode.field(0, decode.string)
        use hook <- decode.field(1, decode.string)
        use received <- decode.field(2, decode.string)
        use waiting <- decode.field(3, sqlight.decode_bool())
        decode.success(#(id, hook, received, waiting))
      },
    ),
  )
  case list.last(page) {
    Error(Nil) -> Ok(Nil)
    Ok(last) -> {
      let ids = list.map(page, fn(row) { row.0 })
      use letters <- result.try(mail.statuses_in(db, connection, ids))
      let letters = set.from_list(list.map(letters, fn(letter) { letter.id }))
      let #(lettered, missing) =
        list.partition(page, fn(row) { set.contains(letters, row.0) })
      use _ <- result.try(
        list.group(lettered, fn(row) { row.1 })
        |> dict.to_list
        |> list.try_each(fn(group) {
          mail.file_in(
            db,
            connection,
            letters_of(group.0),
            list.map(group.1, fn(row) { row.0 }),
          )
        }),
      )
      use _ <- result.try(
        list.try_each(missing, fn(row) {
          let #(id, _, _, waiting) = row
          use <- bool.guard(!waiting, Ok(Nil))
          use delivery <- result.try(storage.one(
            connection,
            "SELECT id,hook,name,session,body FROM webhook_deliveries WHERE id=?",
            [sqlight.text(id)],
            delivery_decoder(),
            "webhook delivery " <> id <> " not found",
          ))
          inbox.post_in(connection, posted(delivery))
          |> result.map_error(input.refused_text)
          |> result.replace(Nil)
        }),
      )
      settle_after(db, connection, inbox, session, #(last.2, last.0))
    }
  }
}

/// A delivery as its session reads it: a bounded preview, with the whole
/// payload a `webhooks.delivery(id)` call away. It is outside data, read once
/// the running turn ends.
fn posted(delivery: Delivery) -> input.Input {
  let preview =
    delivery.body
    |> bit_array.to_string
    |> result.map(fn(text) { scalars.take(text, 4000) })
    |> result.unwrap("[binary payload; read the delivery by id]")
  input.Input(
    delivery.session,
    input.Outside(delivery.name),
    mail_value.Webhook,
    preview,
    preview,
    mail_value.AfterTurn,
    input.Filed(delivery.id, letters_of(delivery.hook)),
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
    waiting(db, connection, [session], [id])
    |> result.map(fn(letters) { latest_error(letters) })
  })
}

pub fn pending_count(
  db: storage.Storage,
  session: String,
  id: String,
) -> Result(Int, Error) {
  storage.snapshot(db, fn(connection) {
    waiting(db, connection, [session], [id]) |> result.map(list.length)
  })
}

/// The letters of `hooks`' deliveries still waiting for `sessions`, the
/// sessions those hooks deliver to, each with its hook.
fn waiting(
  db: storage.Storage,
  connection: sqlight.Connection,
  sessions: List(String),
  hooks: List(String),
) -> Result(List(#(String, mail.Status)), Error) {
  use queued <- result.try(
    mail.queued_in(db, connection, sessions) |> result.map_error(Storage),
  )
  use owners <- result.map(case queued {
    [] -> Ok([])
    _ ->
      query(
        connection,
        "SELECT id,hook FROM webhook_deliveries WHERE hook IN (SELECT value FROM json_each(?)) AND id IN (SELECT value FROM json_each(?))",
        [
          json_list(hooks),
          json_list(list.map(queued, fn(letter) { letter.id })),
        ],
        {
          use id <- decode.field(0, decode.string)
          use hook <- decode.field(1, decode.string)
          decode.success(#(id, hook))
        },
      )
  })
  let owners = dict.from_list(owners)
  list.filter_map(queued, fn(letter) {
    dict.get(owners, letter.id) |> result.map(fn(hook) { #(hook, letter) })
  })
}

/// The error of the most recently stored letter that has one.
fn latest_error(letters: List(#(String, mail.Status))) -> Option(String) {
  list.filter_map(letters, fn(pair) {
    let letter = pair.1
    option.to_result(letter.last_error, Nil)
    |> result.map(fn(error) { #(letter.created_at, letter.id, error) })
  })
  |> list.sort(fn(a, b) {
    case int.compare(b.0, a.0) {
      order.Eq -> string.compare(b.1, a.1)
      other -> other
    }
  })
  |> list.first
  |> result.map(fn(found) { found.2 })
  |> option.from_result
}

fn json_list(values: List(String)) -> sqlight.Value {
  sqlight.text(json.to_string(json.array(values, json.string)))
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
    use _ <- result.try(ensure_session(db, connection, session))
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
  db: storage.Storage,
  connection: sqlight.Connection,
  session: String,
) -> Result(Nil, Error) {
  sessions.standing_in(db, connection, session)
  |> result.map_error(Storage)
  |> result.try(fn(found) {
    case found {
      None -> Error(NotFound)
      Some(_) -> Ok(Nil)
    }
  })
}

fn permission_on(
  db: storage.Storage,
  connection: sqlight.Connection,
  session: String,
) -> Result(Permission, Error) {
  use _ <- result.try(ensure_session(db, connection, session))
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
  storage.snapshot(db, permission_on(db, _, session))
}

pub fn patch_permission(
  db: storage.Storage,
  current: Permission,
  enabled: Bool,
) -> Result(Permission, Error) {
  storage.query(db, fn(connection) {
    use actual <- result.try(permission_on(db, connection, current.session))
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
    permission_on(db, connection, current.session)
  })
}

pub fn list_page(
  db: storage.Storage,
  session: Option(String),
  after: String,
  limit: Int,
) -> Result(List(Overview), Error) {
  storage.snapshot(db, fn(connection) {
    use hooks <- result.try(
      rows(
        connection,
        "SELECT "
          <> columns
          <> " FROM webhook_hooks WHERE (? IS NULL OR session=?) AND id>? ORDER BY id LIMIT ?",
        [
          sqlight.nullable(sqlight.text, session),
          sqlight.nullable(sqlight.text, session),
          sqlight.text(after),
          sqlight.int(limit),
        ],
      ),
    )
    use letters <- result.map(waiting(
      db,
      connection,
      list.map(hooks, fn(hook) { hook.session }) |> list.unique,
      list.map(hooks, fn(hook) { hook.id }),
    ))
    let by_hook = list.group(letters, fn(pair) { pair.0 })
    list.map(hooks, fn(hook) {
      let mine = dict.get(by_hook, hook.id) |> result.unwrap([])
      Overview(hook, list.length(mine), latest_error(mine))
    })
  })
}

/// A delivery's own record, before its letter's status overrides what the
/// letter knows.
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
  "id,hook,session,received_at,delivered_at,attempts,last_error"

/// Each receipt as its letter tells it: a delivery accepted since the inbox
/// existed has a letter, which knows when it was delivered, how often it
/// was tried, and why it waits. A delivery from before keeps its own.
fn with_letters(
  db: storage.Storage,
  connection: sqlight.Connection,
  receipts: List(Receipt),
) -> Result(List(Receipt), Error) {
  use letters <- result.map(
    mail.statuses_in(db, connection, list.map(receipts, fn(found) { found.id }))
    |> result.map_error(Storage),
  )
  told(receipts, letters)
}

/// Each of `receipts` with what its letter, among `letters`, knows.
fn told(receipts: List(Receipt), letters: List(mail.Status)) -> List(Receipt) {
  let letters =
    dict.from_list(list.map(letters, fn(letter) { #(letter.id, letter) }))
  list.map(receipts, fn(found) {
    case dict.get(letters, found.id) {
      Error(Nil) -> found
      Ok(letter) ->
        Receipt(
          ..found,
          delivered_at: case letter.delivered_at {
            Some(at) -> Some(iso_ms(at))
            None -> found.delivered_at
          },
          attempts: letter.attempts,
          deferral: option.or(letter.last_error, found.deferral),
        )
    }
  })
}

/// `ms` as SQLite's `strftime('%Y-%m-%dT%H:%M:%fZ', ms/1000.0, 'unixepoch')`
/// writes it, which is how a delivery's own times are written.
fn iso_ms(ms: Int) -> String {
  let fraction = string.pad_start(int.to_string(ms % 1000), to: 3, with: "0")
  string.replace(albedo_clock.utc_iso(ms), "Z", "." <> fraction <> "Z")
}

/// Historical rows do not depend on the hook still existing. A delivery is
/// pending until it is delivered: until its letter is, or, for one from
/// before the inbox, until its own row says so. A dropped letter was never
/// delivered, so its delivery stays pending, as it always has. Each page
/// reads only its own rows: pending ones from the letters filed under the
/// hook that were never delivered, delivered ones from those that were and
/// from the hook's deliveries from before the inbox, through indexes that
/// hold only rows in that state.
pub fn receipts(
  db: storage.Storage,
  hook: String,
  state: String,
  after: String,
  limit: Int,
) -> Result(List(Receipt), Error) {
  storage.snapshot(db, fn(connection) {
    case state {
      "all" -> {
        use page <- result.try(query(
          connection,
          "SELECT "
            <> receipt_columns
            <> " FROM webhook_deliveries WHERE hook=? AND id>? ORDER BY id LIMIT ?",
          [sqlight.text(hook), sqlight.text(after), sqlight.int(limit)],
          receipt_decoder(),
        ))
        with_letters(db, connection, page)
      }
      "pending" -> {
        use letters <- result.try(
          mail.undelivered_in(db, connection, letters_of(hook), after, limit)
          |> result.map_error(Storage),
        )
        use page <- result.map(lettered(connection, letters))
        told(page, letters)
      }
      "delivered" -> {
        use letters <- result.try(
          mail.delivered_in(db, connection, letters_of(hook), after, limit)
          |> result.map_error(Storage),
        )
        use before <- result.try(query(
          connection,
          "SELECT "
            <> receipt_columns
            <> " FROM webhook_deliveries WHERE hook=? AND delivered_at IS NOT NULL AND id>? ORDER BY id LIMIT ?",
          [sqlight.text(hook), sqlight.text(after), sqlight.int(limit)],
          receipt_decoder(),
        ))
        use page <- result.map(lettered(connection, letters))
        list.append(told(page, letters), before)
        |> list.sort(fn(a, b) { string.compare(a.id, b.id) })
        |> list.take(limit)
      }
      _ -> Ok([])
    }
  })
}

/// The deliveries `letters` belong to, in id order: a delivery's letter has
/// the delivery's id.
fn lettered(
  connection: sqlight.Connection,
  letters: List(mail.Status),
) -> Result(List(Receipt), Error) {
  case letters {
    [] -> Ok([])
    _ ->
      query(
        connection,
        "SELECT "
          <> receipt_columns
          <> " FROM webhook_deliveries WHERE id IN (SELECT value FROM json_each(?)) ORDER BY id",
        [json_list(list.map(letters, fn(letter) { letter.id }))],
        receipt_decoder(),
      )
  }
}

pub fn receipt(
  db: storage.Storage,
  id: String,
) -> Result(#(Receipt, BitArray), Error) {
  storage.snapshot(db, fn(connection) {
    use rows <- result.try(
      query(
        connection,
        "SELECT "
          <> receipt_columns
          <> ",body FROM webhook_deliveries WHERE id=?",
        [sqlight.text(id)],
        {
          use receipt <- decode.then(receipt_decoder())
          use body <- decode.field(7, decode.bit_array)
          decode.success(#(receipt, body))
        },
      ),
    )
    use #(found, body) <- result.try(
      list.first(rows) |> result.replace_error(NotFound),
    )
    use told <- result.try(with_letters(db, connection, [found]))
    case told {
      [found] -> Ok(#(found, body))
      _ -> Error(NotFound)
    }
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
          decode.success(#(
            session,
            name,
            secret,
            header,
            prefix,
            moved_to,
            noted,
          ))
        }
        use credentials <- result.try(query(
          connection,
          "SELECT session,name,secret,signature_header,signature_prefix,moved_to,moved_noted FROM webhook_hooks WHERE id=? AND (enabled=1 OR moved_to IS NOT NULL)",
          [sqlight.text(id)],
          cred_decoder,
        ))
        use #(session, name, secret, header, prefix, moved_to, noted) <- result.try(
          list.first(credentials) |> result.replace_error(NotFound),
        )
        // A session a transfer is still importing takes no deliveries yet.
        use standing <- result.try(
          sessions.standing_in(db, connection, session)
          |> result.map_error(Storage),
        )
        let #(importing, session_moved) = case standing {
          Some(session_info.Standing(importing:, moved:)) -> #(importing, moved)
          None -> #(False, False)
        }
        use <- bool.guard(importing, Error(NotFound))
        let moved = case moved_to, session_moved {
          Some(url), _ -> Some(#(url, noted == 1))
          None, True -> Some(#("", noted == 1))
          None, False -> None
        }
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
            use earlier <- result.try(
              transfer.occurred_in(db, connection, transfer.Webhook, id, key)
              |> result.map_error(Storage),
            )
            case earlier {
              // The daemon this session moved from took it after its export.
              Some(occurrence) -> Ok(option.unwrap(occurrence.detail, key))
              None ->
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
