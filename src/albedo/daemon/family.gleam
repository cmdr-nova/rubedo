//// The daemon's side of session families: the `session_family` and
//// `family_remote` tables and their schema, admission and limits for new
//// children, closing, the revision a family change bumps, remote stubs, and
//// deletion claims. The reads and writes extensions use run here too
//// (`operations`); `sdk/family` checks a caller's capabilities before it
//// calls them and resolves addresses over them.

import albedo/harness/sdk/core_tables
import albedo/harness/sdk/family as families
import albedo/harness/sdk/session_identity.{
  type Address, type Stub, Address, Member, Stub,
} as identity
import albedo_clock

import albedo/daemon/operations
import albedo/daemon/refusal.{type Refusal}
import albedo/daemon/usage
import albedo/harness/sdk/settings
import albedo/harness/sdk/store
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import sqlight

pub type Member =
  identity.Member

pub type Facts {
  Facts(
    root_id: String,
    member: Option(Member),
    revision: Int,
    role: String,
    started_by: Option(String),
    closed: Bool,
  )
}

const schema =
  "
CREATE TABLE IF NOT EXISTS session_family (
 session TEXT PRIMARY KEY REFERENCES sessions(id) ON DELETE CASCADE,
 parent TEXT NOT NULL REFERENCES sessions(id),
 name TEXT NOT NULL,
 depth INTEGER NOT NULL CHECK(depth >= 1),
 created_at INTEGER NOT NULL,
 closed_at INTEGER,
 UNIQUE(parent,name)
);
CREATE INDEX IF NOT EXISTS session_family_parent ON session_family(parent);
CREATE TABLE IF NOT EXISTS family_remote (
 session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
 member TEXT NOT NULL,
 relation TEXT NOT NULL CHECK(relation IN ('parent','child','sibling')),
 name TEXT NOT NULL,
 peer TEXT NOT NULL,
 host TEXT NOT NULL,
 PRIMARY KEY(session,member)
) WITHOUT ROWID;
"

/// Create or upgrade the family tables. Used during installation, not for
/// each family lookup. Storage failures propagate.
pub fn initialise(db: store.Store) -> Result(Nil, String) {
  store.query(db, fn(connection) {
    store.transaction(connection, fn() {
      use _ <- result.try(store.exec(connection, schema))
      store.add_columns(connection, "session_family", [
        #("verifier", "TEXT NOT NULL DEFAULT ''"),
      ])
    })
  })
}

/// The reads and writes `core_store.tables` gathers for `sdk/family`.
pub fn operations() -> core_tables.Family {
  core_tables.Family(
    member: member_in,
    children:,
    named:,
    address:,
    remote:,
    started_by:,
    role:,
    set_role:,
    verifier:,
    set_verifier:,
    peer_closed:,
  )
}

const columns = "session,parent,name,depth,closed_at IS NOT NULL"

/// Every member query: the shared column list, with the given filter.
fn members(filter: String) -> String {
  "SELECT " <> columns <> " FROM session_family " <> filter
}

fn member_decoder() -> decode.Decoder(Member) {
  use session <- decode.field(0, decode.string)
  use parent <- decode.field(1, decode.string)
  use name <- decode.field(2, decode.string)
  use depth <- decode.field(3, decode.int)
  use closed <- decode.field(4, sqlight.decode_bool())
  decode.success(Member(session, parent, name, depth, closed))
}

fn member_rows(
  connection: sqlight.Connection,
  sql: String,
  args: List(sqlight.Value),
) -> Result(List(Member), String) {
  store.rows(connection, sql, args, member_decoder())
}

/// A child's family membership on the caller's connection, or `None` for a
/// root.
pub fn member_in(
  connection: sqlight.Connection,
  session: String,
) -> Result(Option(Member), String) {
  member_rows(connection, members("WHERE session=?"), [sqlight.text(session)])
  |> result.map(fn(found) { list.first(found) |> option.from_result })
}

fn children(
  connection: sqlight.Connection,
  parent: String,
) -> Result(List(Member), String) {
  member_rows(connection, members("WHERE parent=? ORDER BY created_at"), [
    sqlight.text(parent),
  ])
}

fn named(
  connection: sqlight.Connection,
  parent: String,
  name: String,
) -> Result(List(Member), String) {
  member_rows(connection, members("WHERE parent=? AND name=?"), [
    sqlight.text(parent),
    sqlight.text(name),
  ])
}

fn address(
  connection: sqlight.Connection,
  session: String,
) -> Result(Option(Address), String) {
  store.rows(
    connection,
    "SELECT s.id,COALESCE(f.name,NULLIF(s.name,''),s.title) FROM sessions s LEFT JOIN session_family f ON f.session=s.id WHERE s.id=?",
    [sqlight.text(session)],
    {
      use id <- decode.field(0, decode.string)
      use name <- decode.field(1, decode.string)
      decode.success(Address(id, name))
    },
  )
  |> result.map(fn(found) { list.first(found) |> option.from_result })
}

fn remote(
  connection: sqlight.Connection,
  caller: String,
  to: String,
) -> Result(Option(Stub), String) {
  store.rows(
    connection,
    "SELECT member,relation,name,peer,host FROM family_remote WHERE session=?1 AND (member=?2 OR (?2='parent' AND relation='parent') OR name=?2) LIMIT 1",
    [sqlight.text(caller), sqlight.text(to)],
    {
      use member <- decode.field(0, decode.string)
      use relation <- decode.field(1, decode.string)
      use name <- decode.field(2, decode.string)
      use peer <- decode.field(3, decode.string)
      use host <- decode.field(4, decode.string)
      decode.success(Stub(member, relation, name, peer, host))
    },
  )
  |> result.map(fn(found) { list.first(found) |> option.from_result })
}

fn started_by(
  connection: sqlight.Connection,
  session: String,
) -> Result(Option(String), String) {
  store.rows(
    connection,
    "SELECT started_by FROM sessions WHERE id=?",
    [sqlight.text(session)],
    decode.field(0, decode.optional(decode.string), decode.success),
  )
  |> result.map(fn(rows) {
    list.first(rows) |> option.from_result |> option.flatten
  })
}

fn role(
  connection: sqlight.Connection,
  session: String,
) -> Result(Option(String), String) {
  store.rows(
    connection,
    "SELECT role FROM sessions WHERE id=?",
    [sqlight.text(session)],
    decode.field(0, decode.string, decode.success),
  )
  |> result.map(fn(rows) { list.first(rows) |> option.from_result })
}

fn set_role(
  connection: sqlight.Connection,
  session: String,
  value: String,
) -> Result(Nil, String) {
  store.run(connection, "UPDATE sessions SET role=? WHERE id=?", [
    sqlight.text(value),
    sqlight.text(session),
  ])
}

fn verifier(
  connection: sqlight.Connection,
  session: String,
) -> Result(Option(#(String, String)), String) {
  store.rows(
    connection,
    "SELECT COALESCE(s.desired_workspace,s.cwd),f.verifier FROM session_family f JOIN sessions s ON s.id=f.session WHERE f.session=? AND f.verifier<>''",
    [sqlight.text(session)],
    {
      use cwd <- decode.field(0, decode.string)
      use command <- decode.field(1, decode.string)
      decode.success(#(cwd, command))
    },
  )
  |> result.map(fn(found) { list.first(found) |> option.from_result })
}

fn set_verifier(
  connection: sqlight.Connection,
  session: String,
  command: String,
) -> Result(Nil, String) {
  store.run(connection, "UPDATE session_family SET verifier=? WHERE session=?", [
    sqlight.text(command),
    sqlight.text(session),
  ])
}

fn peer_closed(
  connection: sqlight.Connection,
  session: String,
) -> Result(Bool, String) {
  store.one(
    connection,
    "SELECT peer_closed_at IS NOT NULL FROM sessions WHERE id=?",
    [sqlight.text(session)],
    decode.field(0, decode.int, decode.success),
    "session not found",
  )
  |> result.map(fn(value) { value == 1 })
}

/// The `families.Correspondents` lookup over this daemon's mail: a session on
/// another daemon, named by its ID, that wrote to the caller.
pub fn correspondents(db: store.Store) -> families.Correspondents {
  fn(caller, to) {
    let stub = {
      use member <- decode.field(0, decode.string)
      use name <- decode.field(1, decode.string)
      use peer <- decode.field(2, decode.string)
      use host <- decode.field(3, decode.string)
      decode.success(Stub(member, "", name, peer, host))
    }
    store.read(
      db,
      "SELECT r.sender,m.sender_name,r.peer,r.host FROM mail m JOIN mail_remote r ON r.letter=m.id WHERE m.recipient=?1 AND r.sender=?2 LIMIT 1",
      [sqlight.text(caller), sqlight.text(to)],
      stub,
    )
    |> result.map(fn(found) { list.first(found) |> option.from_result })
  }
}

/// Family identity and its membership validator share the caller's store read.
pub fn capture_in(
  connection: sqlight.Connection,
  session: String,
) -> Result(Facts, String) {
  use root <- result.try(root_in(connection, session))
  use revision <- result.try(store.one(
    connection,
    "SELECT family_revision FROM sessions WHERE id=?",
    [sqlight.text(root)],
    decode.field(0, decode.int, decode.success),
    "family root not found",
  ))
  use member <- result.try(member_in(connection, session))
  let role =
    store.one(
      connection,
      "SELECT role FROM sessions WHERE id=?",
      [sqlight.text(session)],
      decode.field(0, decode.string, decode.success),
      "",
    )
    |> result.unwrap("")
  let started_by =
    store.one(
      connection,
      "SELECT started_by FROM sessions WHERE id=?",
      [sqlight.text(session)],
      decode.field(0, decode.optional(decode.string), decode.success),
      "",
    )
    |> result.unwrap(None)
  let closed =
    store.one(
      connection,
      "SELECT peer_closed_at IS NOT NULL FROM sessions WHERE id=?",
      [sqlight.text(session)],
      decode.field(0, decode.int, decode.success),
      "",
    )
    |> result.unwrap(0)
    == 1
  Ok(Facts(root, member, revision, role, started_by, closed))
}

/// The ancestor with no parent of its own. Every row links a new session
/// under one that already exists, so lineages have no cycles; `UNION` stops
/// the walk on a repeated id even so.
fn root_in(
  connection: sqlight.Connection,
  session: String,
) -> Result(String, String) {
  store.one(
    connection,
    "WITH RECURSIVE lineage(id) AS (SELECT ? UNION SELECT f.parent FROM session_family f JOIN lineage l ON f.session=l.id) SELECT id FROM lineage WHERE NOT EXISTS (SELECT 1 FROM session_family f WHERE f.session=lineage.id) LIMIT 1",
    [sqlight.text(session)],
    decode.field(0, decode.string, decode.success),
    "family root not found",
  )
}

/// Called before removing members, while their ancestor links still exist.
pub fn changed_in(
  connection: sqlight.Connection,
  session: String,
) -> Result(Nil, String) {
  use root <- result.try(root_in(connection, session))
  store.run(
    connection,
    "UPDATE sessions SET family_revision=family_revision+1 WHERE id=?",
    [sqlight.text(root)],
  )
}

/// How far a family may grow: how many open children one parent may have,
/// and how many generations below a root.
pub type Limits {
  Limits(children: settings.Limit, depth: settings.Limit)
}

fn children_setting() -> settings.Setting(settings.Limit) {
  settings.limit(
    "maxOpenChildren",
    "Open children",
    "Children one session may have open at once; closing one frees its place. -1 takes the cap away.",
    settings.Limited(12),
    1,
    1000,
  )
}

fn depth_setting() -> settings.Setting(settings.Limit) {
  settings.limit(
    "maxDepth",
    "Nesting depth",
    "Generations of agents below a root session; its children are depth 1. Any agent can mail any session by id, so depth is never needed just to reach someone. -1 lets agents nest without end.",
    settings.Limited(3),
    1,
    1000,
  )
}

/// The `subagents` section, which the daemon declares itself: the limits
/// hold for every child, however it is created.
pub fn limits_section() -> settings.Section(Limits) {
  settings.section(
    "subagents",
    "Subagents",
    settings.Agents,
    [settings.field(children_setting()), settings.field(depth_setting())],
    {
      use children <- settings.value(children_setting())
      use depth <- settings.value(depth_setting())
      decode.success(Limits(children, depth))
    },
    Ok,
  )
}

/// The saved limits, read for every new child so a change applies to the
/// next one.
pub fn limits() -> Result(Limits, String) {
  settings.load_section(limits_section())
}

/// The caller owns the transaction that also creates the child and its task.
pub fn link_in(
  connection: sqlight.Connection,
  child: String,
  parent: String,
  name: String,
  limits: Limits,
) -> Result(Member, Refusal) {
  use _ <- result.try(open_in(connection, parent))
  use _ <- result.try(
    families.valid_name(name)
    |> result.map_error(fn(failure) {
      refusal.ChildAddressInvalid(families.name_text(failure))
    }),
  )
  use above <- result.try(refusal.storage(member_in(connection, parent)))
  let depth = case above {
    Some(member) -> member.depth + 1
    None -> 1
  }
  use #(open, taken) <- result.try(
    store.one(
      connection,
      "SELECT COALESCE(SUM(closed_at IS NULL),0),COALESCE(SUM(name=?2),0) FROM session_family WHERE parent=?1",
      [sqlight.text(parent), sqlight.text(name)],
      {
        use open <- decode.field(0, decode.int)
        use taken <- decode.field(1, decode.int)
        decode.success(#(open, taken > 0))
      },
      "no sibling count",
    )
    |> refusal.storage,
  )
  use _ <- result.try(case limits.depth {
    settings.Limited(deepest) if depth > deepest ->
      Error(refusal.DepthLimit(deepest))
    _ -> Ok(Nil)
  })
  use _ <- result.try(case limits.children {
    settings.Limited(most) if open >= most -> Error(refusal.ChildrenLimit(most))
    _ -> Ok(Nil)
  })
  use _ <- result.try(case taken {
    True -> Error(refusal.ChildAddressTaken(name))
    False -> Ok(Nil)
  })
  use _ <- result.try(
    store.run(
      connection,
      "INSERT INTO session_family(session,parent,name,depth,created_at) VALUES(?,?,?,?,?)",
      [
        sqlight.text(child),
        sqlight.text(parent),
        sqlight.text(name),
        sqlight.int(depth),
        sqlight.int(usage.now()),
      ],
    )
    |> refusal.storage,
  )
  changed_in(connection, parent)
  |> result.replace(Member(child, parent, name, depth, False))
  |> refusal.storage
}

pub fn close(db: store.Store, session: String) -> Result(Nil, String) {
  store.query(db, fn(connection) {
    store.transaction(connection, fn() {
      use found <- result.try(member_in(connection, session))
      case found {
        Some(Member(closed: False, ..)) -> {
          use _ <- result.try(
            store.run(
              connection,
              "UPDATE session_family SET closed_at=? WHERE session=?",
              [sqlight.int(usage.now()), sqlight.text(session)],
            ),
          )
          changed_in(connection, session)
        }
        None -> {
          use closed <- result.try(store.rows(
            connection,
            "UPDATE sessions SET peer_closed_at=? WHERE id=? AND started_by IS NOT NULL AND peer_closed_at IS NULL RETURNING id",
            [sqlight.int(usage.now()), sqlight.text(session)],
            decode.field(0, decode.string, decode.success),
          ))
          case closed {
            [_] -> changed_in(connection, session)
            _ -> Ok(Nil)
          }
        }
        _ -> Ok(Nil)
      }
    })
  })
}

/// Records `stubs` for `session`; a member already recorded is updated.
pub fn record_stubs(
  db: store.Store,
  session: String,
  stubs: List(Stub),
) -> Result(Nil, String) {
  store.query(db, fn(connection) {
    store.transaction(connection, fn() {
      list.try_each(stubs, fn(stub) {
        store.run(
          connection,
          "INSERT INTO family_remote(session,member,relation,name,peer,host) VALUES(?,?,?,?,?,?) ON CONFLICT(session,member) DO UPDATE SET relation=excluded.relation,name=excluded.name,peer=excluded.peer,host=excluded.host",
          [
            sqlight.text(session),
            sqlight.text(stub.member),
            sqlight.text(stub.relation),
            sqlight.text(stub.name),
            sqlight.text(stub.peer),
            sqlight.text(stub.host),
          ],
        )
      })
    })
  })
}

/// A deletion claim blocks child and execution admission for its captured rows.
pub type DeletionRequest {
  DeletionRequest(
    session: String,
    configuration_revision: Int,
    family_revision: Int,
    subtree: Bool,
  )
}

pub type DeletionClaim {
  DeletionClaim(token: String, session: String, captured_count: Int)
}

pub type DeletionMember {
  DeletionMember(id: String, depth: Int)
}

/// Whether a session can take a change right now.
pub type Availability {
  Open
  Missing
  /// A deletion has claimed it.
  Claimed
}

pub fn availability(
  db: sqlight.Connection,
  session: String,
) -> Result(Availability, String) {
  use rows <- result.map(store.rows(
    db,
    "SELECT deletion_id IS NULL FROM sessions WHERE id=?",
    [sqlight.text(session)],
    decode.field(0, decode.int, decode.success),
  ))
  case rows {
    [] -> Missing
    [1, ..] -> Open
    [_, ..] -> Claimed
  }
}

/// `availability` as the refusal a change to the session gets when it is not
/// open.
pub fn open_in(
  db: sqlight.Connection,
  session: String,
) -> Result(Nil, Refusal) {
  case refusal.storage(availability(db, session)) {
    Ok(Open) -> Ok(Nil)
    Ok(Missing) -> Error(refusal.SessionNotFound)
    Ok(Claimed) -> Error(refusal.DeletionInProgress)
    Error(error) -> Error(error)
  }
}

const deletion_membership =
  "WITH RECURSIVE captured(id) AS (SELECT ? UNION SELECT f.session FROM session_family f JOIN captured c ON f.parent=c.id WHERE ?=1) "

pub fn claim_deletion(
  ledger: store.Store,
  request: DeletionRequest,
  token: String,
  deadline: Int,
) -> Result(DeletionClaim, Refusal) {
  store.query(ledger, fn(db) {
    store.transaction_with(db, refusal.Unavailable, fn() {
      use _ <- result.try(case albedo_clock.monotonic_ms() >= deadline {
        True ->
          Error(refusal.Unavailable("deletion admission deadline reached"))
        False -> Ok(Nil)
      })
      use revisions <- result.try(
        store.rows(
          db,
          "SELECT config_revision FROM sessions WHERE id=?",
          [sqlight.text(request.session)],
          decode.field(0, decode.int, decode.success),
        )
        |> refusal.storage,
      )
      use revision <- result.try(case revisions {
        [revision, ..] -> Ok(revision)
        [] -> Error(refusal.SessionNotFound)
      })
      use facts <- result.try(refusal.storage(capture_in(db, request.session)))
      use _ <- result.try(
        case
          revision == request.configuration_revision
          && facts.revision == request.family_revision
        {
          True -> Ok(Nil)
          False -> Error(refusal.ConfigurationChanged)
        },
      )
      let scope = case request.subtree {
        True -> 1
        False -> 0
      }
      use leaf_children <- result.try(
        store.one(
          db,
          "SELECT COUNT(*) FROM session_family WHERE parent=?",
          [sqlight.text(request.session)],
          decode.field(0, decode.int, decode.success),
          "family unavailable",
        )
        |> refusal.storage,
      )
      use _ <- result.try(case !request.subtree && leaf_children > 0 {
        True -> Error(refusal.SessionHasChildren)
        False -> Ok(Nil)
      })
      use active <- result.try(
        store.one(
          db,
          "SELECT EXISTS(SELECT 1 FROM input_turns WHERE session=? AND state='running')",
          [sqlight.text(request.session)],
          decode.field(0, decode.int, decode.success),
          "session activity unavailable",
        )
        |> refusal.storage,
      )
      use _ <- result.try(case !request.subtree && active == 1 {
        True -> Error(refusal.Busy("session must be idle to delete"))
        False -> Ok(Nil)
      })
      use counts <- result.try(
        store.one(
          db,
          deletion_membership
            <> "SELECT COUNT(*),COALESCE(SUM(deletion_id IS NOT NULL),0) FROM sessions WHERE id IN (SELECT id FROM captured)",
          [sqlight.text(request.session), sqlight.int(scope)],
          {
            use count <- decode.field(0, decode.int)
            use locked <- decode.field(1, decode.int)
            decode.success(#(count, locked))
          },
          "family unavailable",
        )
        |> refusal.storage,
      )
      use _ <- result.try(case counts.1 {
        0 -> Ok(Nil)
        _ -> Error(refusal.DeletionInProgress)
      })
      use _ <- result.try(
        store.run(
          db,
          deletion_membership
            <> "UPDATE sessions SET deletion_id=? WHERE id IN (SELECT id FROM captured)",
          [
            sqlight.text(request.session),
            sqlight.int(scope),
            sqlight.text(token),
          ],
        )
        |> refusal.storage,
      )
      use _ <- result.try(
        operations.cancel_deletion_in(db, token) |> refusal.storage,
      )
      Ok(DeletionClaim(token, request.session, counts.0))
    })
  })
}

// An accepted input increments input_order before execution or transcript writes.
const unused_acp =
  "acp=1 AND input_order=0 AND NOT EXISTS(SELECT 1 FROM transcript WHERE session=sessions.id) AND deletion_id IS NULL AND created_at<=? AND NOT EXISTS(SELECT 1 FROM session_family WHERE parent=sessions.id)"

pub fn unused_acp_sessions(
  ledger: store.Store,
  cutoff: Int,
) -> Result(List(String), String) {
  store.query(ledger, fn(db) {
    store.rows(
      db,
      "SELECT id FROM sessions WHERE " <> unused_acp,
      [sqlight.int(cutoff)],
      decode.field(0, decode.string, decode.success),
    )
  })
}

pub fn claim_unused_acp(
  ledger: store.Store,
  session: String,
  cutoff: Int,
  token: String,
) -> Result(Option(DeletionClaim), String) {
  store.query(ledger, fn(db) {
    use claimed <- result.try(store.rows(
      db,
      "UPDATE sessions SET deletion_id=? WHERE id=? AND "
        <> unused_acp
        <> " RETURNING id",
      [sqlight.text(token), sqlight.text(session), sqlight.int(cutoff)],
      decode.field(0, decode.string, decode.success),
    ))
    Ok(case claimed {
      [_] -> Some(DeletionClaim(token, session, 1))
      _ -> None
    })
  })
}

/// Keyset pages retain deepest-first order even as earlier rows disappear.
pub fn deletion_members(
  ledger: store.Store,
  claim: DeletionClaim,
  after_member: Option(DeletionMember),
) -> Result(List(DeletionMember), String) {
  let depth = option.map(after_member, fn(member) { member.depth })
  let id = option.map(after_member, fn(member) { member.id })
  store.read(
    ledger,
    "SELECT s.id,COALESCE(f.depth,0) FROM sessions s LEFT JOIN session_family f ON f.session=s.id WHERE s.deletion_id=? AND (? IS NULL OR COALESCE(f.depth,0)<? OR (COALESCE(f.depth,0)=? AND s.id>?)) ORDER BY COALESCE(f.depth,0) DESC,s.id LIMIT 200",
    [
      sqlight.text(claim.token),
      sqlight.nullable(sqlight.int, depth),
      sqlight.nullable(sqlight.int, depth),
      sqlight.nullable(sqlight.int, depth),
      sqlight.nullable(sqlight.text, id),
    ],
    {
      use id <- decode.field(0, decode.string)
      use depth <- decode.field(1, decode.int)
      decode.success(DeletionMember(id, depth))
    },
  )
}

pub fn release_deletion(
  ledger: store.Store,
  claim: DeletionClaim,
) -> Result(Nil, String) {
  store.write(
    ledger,
    "UPDATE sessions SET deletion_id=NULL WHERE deletion_id=?",
    [sqlight.text(claim.token)],
  )
}
