//// Durable hook definitions. All mutations run on the daemon store owner.

import albedo_ext_webhooks/generated/sql/deliveries_sql
import albedo_ext_webhooks/generated/sql/ledger_sql
import albedo_ext_webhooks/generated/sql/receipts_sql
import albedo_ext_webhooks/generated/sql/settlement_sql
import albedo_sdk/letter as mail_value
import albedo_sqlite

import albedo_bytes/digest
import albedo_bytes/ids
import albedo_bytes/scalars
import albedo_clock
import albedo_sdk/credentials
import albedo_sdk/input
import albedo_sdk/mail
import albedo_sdk/selection
import albedo_sdk/session_info
import albedo_sdk/sessions
import albedo_sdk/settings
import albedo_sdk/storage
import albedo_sdk/transfer
import albedo_sdk/webhook_address as webhook_intake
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

pub type Receipt =
  receipts_sql.ReceiptRow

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

pub type Delivery =
  deliveries_sql.DeliveryRow

fn hook_from_row(row: ledger_sql.HookRow) -> Hook {
  Hook(
    row.id,
    row.session,
    row.name,
    row.enabled == 1,
    row.signature_header,
    row.signature_prefix,
    row.revision,
  )
}

/// Creates or upgrades the webhook tables, after the inbox they refer to.
pub fn initialise(
  db: storage.Storage,
  inbox: input.Inbox,
) -> Result(Nil, String) {
  use _ <- result.try(inbox.initialise(db))
  storage.query(db, fn(connection) {
    use _ <- result.try(ledger_sql.initialise_schema(db: connection))
    use _ <- result.try(ledger_sql.add_revision(db: connection))
    // `moved_to` is set once the hook's session moved to another daemon: its
    // url there, or '' when it has none. `moved_noted` once a refused
    // delivery told the session.
    use _ <- result.try(ledger_sql.add_hook_columns(db: connection))
    // `secret_ref` holds a copy of `secret` when that is a staged-secret
    // reference (`credentials.SecretColumn`).
    use _ <- result.try(ledger_sql.add_secret_ref(db: connection))
    // Build indexes after the columns they reference exist.
    use _ <- result.try(ledger_sql.initialise_indexes(db: connection))
    use checked <- result.try(ledger_sql.upgrade_done(db: connection))
    use <- bool.guard(checked != [], Ok(Nil))
    use _ <- result.try(settle(db, connection, inbox, None))
    ledger_sql.initialise(db: connection, done_at: albedo_clock.system_ms())
  })
}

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
  let selected = case session {
    None ->
      settlement_sql.settle_all(
        db: connection,
        received: received,
        id: id,
        limit: settle_page,
      )
    Some(session) ->
      settlement_sql.settle_session(
        db: connection,
        session: session,
        received: received,
        id: id,
        limit: settle_page,
      )
  }
  use page <- result.try(selected)
  case list.last(page) {
    Error(Nil) -> Ok(Nil)
    Ok(last) -> {
      let ids = list.map(page, fn(row) { row.id })
      use letters <- result.try(mail.statuses_in(db, connection, ids))
      let letters = set.from_list(list.map(letters, fn(letter) { letter.id }))
      let #(lettered, missing) =
        list.partition(page, fn(row) { set.contains(letters, row.id) })
      use _ <- result.try(
        list.group(lettered, fn(row) { row.hook })
        |> dict.to_list
        |> list.try_each(fn(group) {
          mail.file_in(
            db,
            connection,
            letters_of(group.0),
            list.map(group.1, fn(row) { row.id }),
          )
        }),
      )
      use _ <- result.try(
        list.try_each(missing, fn(row) {
          use <- bool.guard(row.waiting != 1, Ok(Nil))
          let id = row.id
          use delivery <- result.try(
            deliveries_sql.settle_after(db: connection, id: id)
            |> albedo_sqlite.first(
              missing: "webhook delivery " <> id <> " not found",
            ),
          )
          inbox.post_in(connection, posted(delivery))
          |> result.map_error(input.refused_text)
          |> result.replace(Nil)
        }),
      )
      settle_after(db, connection, inbox, session, #(last.received_at, last.id))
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

fn agent_manage(
  db: sqlight.Connection,
  session: String,
) -> Result(Bool, Error) {
  ledger_sql.permission_on(db:, session:)
  |> result.map_error(Storage)
  |> result.map(fn(rows) {
    case rows {
      [row] -> row.agent_manage == 1
      _ -> False
    }
  })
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

/// Only the human-facing management path may grant agent self-management.
pub fn allow_agent(
  db: storage.Storage,
  session: String,
  enabled: Bool,
) -> Result(Nil, Error) {
  storage.query(
    db,
    ledger_sql.upsert_permission(
      db: _,
      session: Some(session),
      enabled: case enabled {
        True -> 1
        False -> 0
      },
    ),
  )
  |> result.map_error(Storage)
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
      ledger_sql.delivery_owners(
        db: connection,
        hooks: json_list(hooks),
        ids: json_list(list.map(queued, fn(letter) { letter.id })),
      )
      |> result.map_error(Storage)
      |> result.map(list.map(_, fn(row) { #(row.id, row.hook) }))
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

fn json_list(values: List(String)) -> String {
  json.to_string(json.array(values, json.string))
}

pub fn list(
  db: storage.Storage,
  actor: Actor,
  session: String,
) -> Result(List(Hook), Error) {
  storage.snapshot(db, fn(connection) {
    use _ <- result.try(permitted(connection, actor, session))
    ledger_sql.list(db: connection, session: session)
    |> result.map(list.map(_, hook_from_row))
    |> result.map_error(Storage)
  })
}

/// Every session's hooks and the current session's management setting.
pub fn management_overview(
  db: storage.Storage,
  session: String,
) -> Result(#(List(Overview), Bool), Error) {
  storage.snapshot(db, fn(connection) {
    use rows <- result.try(
      ledger_sql.list_all(db: connection) |> result.map_error(Storage),
    )
    use agent <- result.try(agent_manage(connection, session))
    case rows {
      [] -> Ok(#([], agent))
      _ ->
        overviews_in(db, connection, list.map(rows, hook_from_row))
        |> result.map(fn(items) { #(items, agent) })
    }
  })
}

/// A hook by id in whichever session it targets. Only the human path uses
/// this; the agent's lookups stay scoped to its own session.
pub fn find(db: storage.Storage, id: String) -> Result(Hook, Error) {
  storage.snapshot(db, find_in(_, id))
}

pub fn find_in(db: sqlight.Connection, id: String) -> Result(Hook, Error) {
  ledger_sql.find(db:, id:)
  |> result.map_error(Storage)
  |> albedo_sqlite.first(missing: NotFound)
  |> result.map(hook_from_row)
}

fn find_owned(
  db: sqlight.Connection,
  actor: Actor,
  session: String,
  id: String,
) -> Result(Hook, Error) {
  use _ <- result.try(permitted(db, actor, session))
  ledger_sql.find_owned(db: db, id: id, session: session)
  |> result.map(list.map(_, hook_from_row))
  |> result.map_error(Storage)
  |> albedo_sqlite.first(missing: NotFound)
}

fn mutate_owned(
  db: storage.Storage,
  actor: Actor,
  session: String,
  id: String,
  modify: fn(sqlight.Connection) -> Result(List(ledger_sql.HookRow), String),
) -> Result(Hook, Error) {
  storage.query(db, fn(connection) {
    use _ <- result.try(find_owned(connection, actor, session, id))
    modify(connection)
    |> result.map_error(Storage)
    |> albedo_sqlite.first(missing: Conflict)
    |> result.map(hook_from_row)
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
      "intake_url",
      json.nullable(option.from_result(port), fn(port) {
        json.string(webhook_intake.delivery_url(port, hook.id))
      }),
    ),
    #("signature_header", json.string(hook.signature_header)),
    #("signature_prefix", json.string(hook.signature_prefix)),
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
  create_at(db, settings.home(), actor, session, name, supplied_secret)
}

pub fn create_at(
  db: storage.Storage,
  home: String,
  actor: Actor,
  session: String,
  name: String,
  supplied_secret: Option(String),
) -> Result(Provisioned, Error) {
  create_configured_at(
    db,
    home,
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
  create_configured_at(
    db,
    settings.home(),
    actor,
    session,
    definition,
    supplied_secret,
  )
}

pub fn create_configured_at(
  db: storage.Storage,
  home: String,
  actor: Actor,
  session: String,
  definition: Definition,
  supplied_secret: Option(String),
) -> Result(Provisioned, Error) {
  use _ <- result.try(validate_definition(definition))
  use secret <- result.try(secret_value(supplied_secret))
  let id = new_id()
  // The key is staged in creds.json and the row that stores its reference is
  // inserted under the settings lock. A failed insert drops the staged key;
  // a crash between the two leaves an orphan that `sweep_secrets` removes.
  use hook <- result.map(
    replace_secret(home, id, secret, fn(reference) {
      storage.query(db, fn(connection) {
        use _ <- result.try(ensure_settled(db, connection, session))
        use _ <- result.try(permitted(connection, actor, session))
        use existing <- result.try(
          ledger_sql.find_hook_by_name(
            db: connection,
            session: session,
            name: definition.name,
          )
          |> result.map_error(Storage),
        )
        case existing {
          [_, ..] -> Error(Invalid("name already used"))
          [] ->
            ledger_sql.insert_hook_within_limit(
              db: connection,
              id: id,
              session: session,
              name: definition.name,
              secret: reference,
              secret_ref: reference,
              enabled: case definition.enabled {
                True -> 1
                False -> 0
              },
              header: string.lowercase(definition.header),
              prefix: definition.prefix,
            )
            |> result.map(list.map(_, hook_from_row))
            |> result.map_error(Storage)
            |> albedo_sqlite.first(missing: Invalid(
              "session webhook limit reached",
            ))
        }
      })
    }),
  )
  Provisioned(hook, secret)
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
      ledger_sql.find_other_hook_by_name(
        db: connection,
        session: current.session,
        name: definition.name,
        id: current.id,
      )
      |> result.map_error(Storage),
    )
    use _ <- result.try(case duplicates {
      [] -> Ok(Nil)
      _ -> Error(Invalid("name already used"))
    })
    ledger_sql.update_hook_at_revision(
      db: connection,
      name: definition.name,
      enabled: case definition.enabled {
        True -> 1
        False -> 0
      },
      signature_header: string.lowercase(definition.header),
      prefix: definition.prefix,
      id: current.id,
      session: current.session,
      revision: current.revision,
    )
    |> result.map(list.map(_, hook_from_row))
    |> result.map_error(Storage)
    |> albedo_sqlite.first(missing: Conflict)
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

/// Refuses a key edit to a session a transfer is still importing, as
/// `Conflict`: its activation replaces every imported key, so the edit
/// would be lost. Checked in the writer transaction that saves the key, so
/// it orders with the activation.
fn ensure_settled(
  db: storage.Storage,
  connection: sqlight.Connection,
  session: String,
) -> Result(Nil, Error) {
  use standing <- result.try(
    sessions.standing_in(db, connection, session)
    |> result.map_error(Storage),
  )
  case standing {
    None -> Error(NotFound)
    Some(session_info.Standing(importing: True, ..)) -> Error(Conflict)
    Some(_) -> Ok(Nil)
  }
}

fn permission_on(
  db: storage.Storage,
  connection: sqlight.Connection,
  session: String,
) -> Result(Permission, Error) {
  use _ <- result.try(ensure_session(db, connection, session))
  ledger_sql.permission_on(db: connection, session: session)
  |> result.map(
    list.map(_, fn(row) {
      Permission(session, row.agent_manage == 1, row.revision)
    }),
  )
  |> result.map_error(Storage)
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
      ledger_sql.upsert_permission(
        db: connection,
        session: Some(current.session),
        enabled: case enabled {
          True -> 1
          False -> 0
        },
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
    let selected = case session {
      None -> ledger_sql.page_all(db: connection, after: after, limit: limit)
      Some(session) ->
        ledger_sql.page_session(
          db: connection,
          session: session,
          after: after,
          limit: limit,
        )
    }
    use hooks <- result.try(
      selected
      |> result.map_error(Storage),
    )
    overviews_in(db, connection, list.map(hooks, hook_from_row))
  })
}

/// Add queue state on the same connection used to read the hook.
pub fn overview_in(
  db: storage.Storage,
  connection: sqlight.Connection,
  hook: Hook,
) -> Result(Overview, Error) {
  overviews_in(db, connection, [hook])
  |> albedo_sqlite.first(missing: NotFound)
}

fn overviews_in(
  db: storage.Storage,
  connection: sqlight.Connection,
  hooks: List(Hook),
) -> Result(List(Overview), Error) {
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
}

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
        receipts_sql.ReceiptRow(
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
        use page <- result.try(
          receipts_sql.list_delivery_receipts_after(
            db: connection,
            hook: hook,
            after: after,
            limit: limit,
          )
          |> result.map_error(Storage),
        )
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
        use before <- result.try(
          receipts_sql.list_delivered_receipts_after(
            db: connection,
            hook: hook,
            after: after,
            limit: limit,
          )
          |> result.map_error(Storage),
        )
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
      receipts_sql.lettered(
        db: connection,
        ids: json_list(list.map(letters, fn(letter) { letter.id })),
      )
      |> result.map_error(Storage)
  }
}

pub fn receipt(
  db: storage.Storage,
  id: String,
) -> Result(#(Receipt, BitArray), Error) {
  storage.snapshot(db, fn(connection) {
    use row <- result.try(
      receipts_sql.receipt_with_body(db: connection, id:)
      |> result.map_error(Storage)
      |> albedo_sqlite.first(missing: NotFound),
    )
    let found =
      receipts_sql.ReceiptRow(
        id: row.id,
        hook: row.hook,
        session: row.session,
        received_at: row.received_at,
        delivered_at: row.delivered_at,
        attempts: row.attempts,
        deferral: row.deferral,
      )
    use told <- result.try(with_letters(db, connection, [found]))
    case told {
      [found] -> Ok(#(found, row.body))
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
  rotate_at(db, settings.home(), actor, session, id, revision, supplied_secret)
}

pub fn rotate_at(
  db: storage.Storage,
  home: String,
  actor: Actor,
  session: String,
  id: String,
  revision: Int,
  supplied_secret: Option(String),
) -> Result(Provisioned, Error) {
  use secret <- result.try(secret_value(supplied_secret))
  // Refuse a request that cannot rotate before staging anything.
  use _ <- result.try(get(db, actor, session, id))
  // The new key is staged under a fresh name while the old one stays active,
  // and the revision-checked update selects it. A failed save or update
  // leaves the old key working, and of two rotations at one revision only
  // the one whose update commits publishes its key. The settings lock is held
  // from the stage to the cleanup, so cleanup and sweeps order by that
  // commit, never by a clock.
  use hook <- result.map(
    replace_secret(home, id, secret, fn(reference) {
      storage.query(db, fn(connection) {
        use _ <- result.try(ensure_settled(db, connection, session))
        use _ <- result.try(find_owned(connection, actor, session, id))
        ledger_sql.rotate(
          db: connection,
          id: id,
          session: session,
          revision: revision,
          secret: reference,
          secret_ref: Some(reference),
        )
        |> result.map_error(Storage)
        |> albedo_sqlite.first(missing: Conflict)
        |> result.map(hook_from_row)
      })
    }),
  )
  Provisioned(hook, secret)
}

fn secret_value(supplied: Option(String)) -> Result(String, Error) {
  case supplied {
    None -> Ok(new_secret())
    Some(secret) ->
      case
        string.code_unit_size(secret) >= 16
        && string.code_unit_size(secret) <= 4096
      {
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
  mutate_owned(db, actor, session, id, ledger_sql.configure(
    db: _,
    id: id,
    session: session,
    revision: revision,
    header: string.lowercase(header),
    prefix: prefix,
  ))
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
    string.code_unit_size(text) > 0
    && string.code_unit_size(text) <= 64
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
    string.code_unit_size(prefix) <= 32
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
    ledger_sql.set_enabled(
      db: _,
      id: id,
      session: session,
      revision: revision,
      enabled: case enabled {
        True -> 1
        False -> 0
      },
    ),
  )
}

pub fn delete(
  db: storage.Storage,
  actor: Actor,
  session: String,
  id: String,
  revision: Int,
) -> Result(Hook, Error) {
  delete_at(db, settings.home(), actor, session, id, revision)
}

pub fn delete_at(
  db: storage.Storage,
  home: String,
  actor: Actor,
  session: String,
  id: String,
  revision: Int,
) -> Result(Hook, Error) {
  use deleted <- result.map(
    storage.query(db, fn(connection) {
      use _ <- result.try(find_owned(connection, actor, session, id))
      ledger_sql.delete(
        db: connection,
        id: id,
        session: session,
        revision: revision,
      )
      |> result.map_error(Storage)
      |> albedo_sqlite.first(missing: Conflict)
    }),
  )
  // The row is gone, so its key can no longer verify anything. The delete
  // does not read creds.json, so an unreadable file cannot stop it, and a
  // failure to remove the key here leaves it for `sweep_secrets`.
  let _ =
    credentials.forget(
      home,
      creds_section,
      deleted.id,
      credentials.SecretColumn(deleted.secret, deleted.secret_ref),
    )
  hook_from_row(ledger_sql.HookRow(
    id: deleted.id,
    session: deleted.session,
    name: deleted.name,
    enabled: deleted.enabled,
    signature_header: deleted.signature_header,
    signature_prefix: deleted.signature_prefix,
    revision: deleted.revision,
  ))
}

/// Removes the keys in creds.json that no hook selects: those of deleted
/// hooks, including the hooks a session deletion cascaded, and those an
/// interrupted create or rotation staged. It reads the hooks under the
/// settings lock that every key change holds until its cleanup.
pub fn sweep_secrets(db: storage.Storage, home: String) -> Result(Nil, String) {
  credentials.sweep(home, creds_section, fn() {
    use rows <- result.map(storage.reading(db, ledger_sql.secret_refs(db: _)))
    dict.from_list(
      list.map(rows, fn(row) {
        #(row.id, credentials.SecretColumn(row.secret, row.secret_ref))
      }),
    )
  })
}

/// The hooks of `sessions` that still take deliveries here.
pub fn for_sessions(
  db: storage.Storage,
  sessions: List(String),
) -> Result(List(Hook), String) {
  storage.reading(db, ledger_sql.for_sessions(
    db: _,
    sessions_json: json.to_string(json.array(sessions, json.string)),
  ))
  |> result.map(list.map(_, hook_from_row))
}

/// Refuses the hook's deliveries from now on with 410 naming `url`, its url
/// on the daemon its session moved to ('' when it has none there).
pub fn retire(
  db: storage.Storage,
  id: String,
  url: String,
) -> Result(Nil, String) {
  storage.writing(db, ledger_sql.retire(db: _, url: Some(url), id: id))
}

/// For a delivery its moved session refused: retires its hook, answering
/// the hook's name the first time, when the session should be told.
pub fn refuse_delivery(
  db: storage.Storage,
  delivery: String,
) -> Result(Option(String), String) {
  storage.query(db, ledger_sql.refuse_delivery(db: _, delivery: delivery))
  |> albedo_sqlite.optional_first
}

/// Deliveries with an event id that hooks of `sessions` accepted from
/// `since_ms` on: hook, event id and delivery id.
pub fn events_since(
  db: storage.Storage,
  sessions: List(String),
  since_ms: Int,
) -> Result(List(#(String, String, String)), String) {
  storage.reading(db, ledger_sql.events_since(
    db: _,
    sessions: json.to_string(json.array(sessions, json.string)),
    since: int.to_float(since_ms) /. 1000.0,
  ))
  |> result.map(list.map(_, fn(row) { #(row.hook, row.event_key, row.id) }))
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
  accept_at(db, inbox, settings.home(), id, headers, body, event_key)
}

pub fn accept_at(
  db: storage.Storage,
  inbox: input.Inbox,
  home: String,
  id: String,
  headers: List(#(String, String)),
  body: BitArray,
  event_key: Option(String),
) -> Result(String, Error) {
  case bit_array.byte_size(body) > 65_536, invalid_event_key(event_key) {
    True, _ -> Error(Invalid("webhook body exceeds 64 KiB"))
    _, True -> Error(Invalid("event id must be 1–128 bytes with no newlines"))
    False, False -> {
      // creds.json is read under the settings lock, so read it before taking
      // the writer. Only a hook whose column holds a reference needs it: an
      // unreadable file leaves hooks with legacy keys working. A rotation
      // that commits between the two reads is read again, not refused.
      use staged <- consistently(home)
      storage.query(db, fn(connection) {
        use row <- result.try(
          ledger_sql.find_hook_for_delivery(db: connection, id: id)
          |> result.map_error(Storage)
          |> albedo_sqlite.first(missing: NotFound),
        )
        let session = row.session
        let name = row.name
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
        let moved = case row.moved_to, session_moved {
          Some(url), _ -> Some(#(url, row.moved_noted == 1))
          None, True -> Some(#("", row.moved_noted == 1))
          None, False -> None
        }
        let signature =
          list.key_find(headers, row.signature_header) |> result.unwrap("")
        let column = credentials.SecretColumn(row.secret, row.secret_ref)
        // Once no rereads remain, the missing key verifies nothing.
        use <- bool.guard(
          credentials.misses(staged, id, column),
          Ok(credentials.Reread(Error(Unauthorized))),
        )
        use secret <- result.try(
          credentials.resolve(staged, id, column)
          |> result.map_error(Storage),
        )
        use <- answer
        case verify(body, signature, secret, row.signature_prefix), moved {
          False, _ -> Error(Unauthorized)
          // Refused for good: the first refusal marks the hook noted, so only
          // it tells the session.
          True, Some(#(url, noted)) -> {
            use _ <- result.try(
              ledger_sql.mark_move_noted(db: connection, id: id)
              |> result.map_error(Storage),
            )
            let url = case url {
              "" -> None
              url -> Some(url)
            }
            Error(Gone(session, name, url, !noted))
          }
          True, None ->
            case selection.deliverable_in(db, connection, session, "webhooks") {
              False -> Error(NotFound)
              True ->
                case event_key {
                  Some(key) -> {
                    use earlier <- result.try(
                      transfer.occurred_in(
                        db,
                        connection,
                        transfer.Webhook,
                        id,
                        key,
                      )
                      |> result.map_error(Storage),
                    )
                    case earlier {
                      // The daemon this session moved from took it after its export.
                      Some(occurrence) ->
                        Ok(option.unwrap(occurrence.detail, key))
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
        }
      })
    }
  }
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
    deliveries_sql.DeliveryRow(delivery_id, id, name, session, body),
    digest,
    event_key,
  ))
  case inserted, event_key {
    [delivery_id, ..], _ -> Ok(delivery_id)
    [], None -> Error(Overloaded)
    [], Some(key) -> {
      use found <- result.try(
        ledger_sql.enqueue_new(db: connection, id: id, key: key)
        |> result.map(list.map(_, fn(row) { #(row.id, row.body_sha256) }))
        |> result.map_error(Storage),
      )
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
  storage.transaction_with(connection, Storage, fn() {
    use inserted <- result.try(
      ledger_sql.enqueue(
        db: connection,
        id: Some(delivery.id),
        hook: delivery.hook,
        name: delivery.name,
        session: delivery.session,
        body: delivery.body,
        digest: digest,
        event_key: event_key,
      )
      |> result.map_error(Storage),
    )
    case inserted {
      [] -> Ok([])
      _ ->
        case inbox.post_in(connection, posted(delivery)) {
          Ok(_) -> Ok(inserted)
          Error(input.Full) -> Error(Overloaded)
          Error(input.Failed(message)) -> Error(Storage(message))
        }
    }
  })
}

fn invalid_event_key(key: Option(String)) -> Bool {
  case key {
    None -> False
    Some(value) ->
      string.code_unit_size(value) == 0
      || string.code_unit_size(value) > 128
      || string.contains(value, "\r")
      || string.contains(value, "\n")
  }
}

/// Reading an accepted payload is not a management operation. The target
/// session owns its inbox whether or not agent provisioning is enabled.
pub fn delivery(
  db: storage.Storage,
  session: String,
  id: String,
) -> Result(Delivery, Error) {
  storage.snapshot(db, deliveries_sql.delivery(db: _, id: id, session: session))
  |> result.map_error(Storage)
  |> albedo_sqlite.first(missing: NotFound)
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
/// accepted, and the digests are compared in constant time. An empty `secret`
/// always returns `False`.
pub fn verify(
  body: BitArray,
  signature: String,
  secret: String,
  prefix: String,
) -> Bool {
  use <- bool.guard(secret == "", False)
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

/// Runs `attempt` with the staged keys, as `credentials.consistently`, and
/// answers what it decided.
fn consistently(
  home: String,
  attempt: fn(Result(credentials.Staged, String)) ->
    Result(credentials.Read(Result(a, Error)), Error),
) -> Result(a, Error) {
  credentials.consistently(home, creds_section, attempt) |> result.flatten
}

fn answer(
  decide: fn() -> Result(a, Error),
) -> Result(credentials.Read(Result(a, Error)), Error) {
  Ok(credentials.Answer(decide()))
}

fn new_id() -> String {
  ids.random_hex(16)
}

fn new_secret() -> String {
  ids.random_url(32)
}

const creds_section = "webhooks"

fn replace_secret(
  home: String,
  id: String,
  secret: String,
  commit: fn(String) -> Result(a, Error),
) -> Result(a, Error) {
  credentials.replace(home, creds_section, id, secret, commit, Storage)
}
