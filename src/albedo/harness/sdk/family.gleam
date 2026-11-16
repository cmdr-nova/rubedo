//// Which session spawned which, and the family operations extensions use. A
//// root session has no row; a child's row names its parent, the name its
//// siblings and parent address it by, and its depth. Names resolve only inside
//// a family: anything further away is addressed by session id, so a title
//// shared by two unrelated sessions cannot misdirect.
////
//// The daemon keeps family admission, limits, closing, revisions, remote stubs
//// and deletion claims in `albedo/daemon/family`, on these same tables.

import albedo/harness/sdk/session_identity.{Address, Here, Member, Stub, There} as identity
import albedo/harness/sdk/storage
import albedo/harness/sdk/store
import albedo/text_scalars
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

/// This module's path, as `capability.functions` names it.
const module = "albedo/harness/sdk/family"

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
pub fn initialise(db: storage.Storage) -> Result(Nil, String) {
  storage.query(db, fn(connection) {
    store.transaction(connection, fn() {
      use _ <- result.try(store.exec(connection, schema))
      store.add_columns(connection, "session_family", [
        #("verifier", "TEXT NOT NULL DEFAULT ''"),
      ])
    })
  })
}

const columns = "session,parent,name,depth,closed_at IS NOT NULL"

/// Every member query: the shared column list, with the given filter.
fn members(filter: String) -> String {
  "SELECT " <> columns <> " FROM session_family " <> filter
}

fn decoder() -> decode.Decoder(identity.Member) {
  use session <- decode.field(0, decode.string)
  use parent <- decode.field(1, decode.string)
  use name <- decode.field(2, decode.string)
  use depth <- decode.field(3, decode.int)
  use closed <- decode.field(4, sqlight.decode_bool())
  decode.success(Member(session, parent, name, depth, closed))
}

fn rows(
  connection: sqlight.Connection,
  sql: String,
  args: List(sqlight.Value),
) -> Result(List(identity.Member), String) {
  store.rows(connection, sql, args, decoder())
}

/// `get` on the caller's connection, for reads inside its transaction.
/// Only core calls this: it reads through a raw connection, which no
/// capability check covers, so the `albedo_extension_raw_store` lint
/// refuses it in extension code.
pub fn member_in(
  connection: sqlight.Connection,
  session: String,
) -> Result(Option(identity.Member), String) {
  rows(connection, members("WHERE session=?"), [sqlight.text(session)])
  |> result.map(fn(found) { list.first(found) |> option.from_result })
}

/// Why a family address is refused.
pub type NameFailure {
  /// Not 1 to 32 lowercase ASCII letters, digits, hyphens or underscores.
  BadShape
  /// One of the addresses the family already uses: parent, self, all.
  Reserved(name: String)
}

/// The sentence shown to the person.
pub fn name_text(failure: NameFailure) -> String {
  case failure {
    BadShape -> "name must be 1-32 characters of a-z, 0-9, '-' or '_'"
    Reserved(name) -> "'" <> name <> "' is reserved"
  }
}

/// Validate a family address of 1 to 32 lowercase ASCII letters, digits,
/// hyphens, or underscores. Reject the reserved names parent, self, and all.
pub fn valid_name(name: String) -> Result(Nil, NameFailure) {
  let allowed = string.to_graphemes("abcdefghijklmnopqrstuvwxyz0123456789-_")
  case
    name != ""
    && text_scalars.length(name) <= 32
    && list.all(string.to_graphemes(name), list.contains(allowed, _))
  {
    False -> Error(BadShape)
    True ->
      case name {
        "parent" | "self" | "all" -> Error(Reserved(name))
        _ -> Ok(Nil)
      }
  }
}

/// Read the session ID that started a peer. Missing sessions and sessions
/// without a recorded initiator return `None`; database failures return errors.
/// It answers another session's ID, so it is gated under `Sessions`.
pub fn started_by(
  db: storage.Storage,
  session: String,
) -> Result(Option(String), String) {
  use _ <- result.try(storage.permit(db, module, "started_by"))
  initiator(db, session)
}

/// `started_by` without the capability check, for `owns`, which answers
/// only whether `caller` started the session.
fn initiator(
  db: storage.Storage,
  session: String,
) -> Result(Option(String), String) {
  storage.read(
    db,
    "SELECT started_by FROM sessions WHERE id=?",
    [sqlight.text(session)],
    decode.field(0, decode.optional(decode.string), decode.success),
  )
  |> result.map(fn(rows) {
    list.first(rows) |> option.from_result |> option.flatten
  })
}

/// Whether `caller` is the target's parent or started it as a peer, so it may
/// stop, switch, close or restart it. Lookup failures do not grant ownership.
pub fn owns(db: storage.Storage, caller: String, target: String) -> Bool {
  case member(db, target), initiator(db, target) {
    Ok(Some(member)), _ if member.parent == caller -> True
    _, Ok(Some(owner)) if owner == caller -> True
    _, _ -> False
  }
}

/// Read free-form role metadata, or an empty string if the session is absent.
pub fn role(db: storage.Storage, session: String) -> Result(String, String) {
  storage.read(
    db,
    "SELECT role FROM sessions WHERE id=?",
    [sqlight.text(session)],
    decode.field(0, decode.string, decode.success),
  )
  |> result.map(fn(rows) { list.first(rows) |> result.unwrap("") })
}

/// Trim and save role metadata. Reject more than 512 Unicode scalar values.
/// This updates an existing session and does not create one.
pub fn set_role(
  db: storage.Storage,
  session: String,
  value: String,
) -> Result(Nil, String) {
  use _ <- result.try(storage.permit(db, module, "set_role"))
  let value = string.trim(value)
  case text_scalars.length(value) <= 512 {
    False -> Error("role is at most 512 characters")
    True ->
      storage.write(db, "UPDATE sessions SET role=? WHERE id=?", [
        sqlight.text(value),
        sqlight.text(session),
      ])
  }
}

/// Read a child's family membership, or `None` when there is no family row.
/// The membership names the parent's session ID, so it is gated under
/// `Sessions`.
pub fn get(
  db: storage.Storage,
  session: String,
) -> Result(Option(identity.Member), String) {
  use _ <- result.try(storage.permit(db, module, "get"))
  member(db, session)
}

/// `get` without the capability check, for this module's own answers that
/// name no other session.
fn member(
  db: storage.Storage,
  session: String,
) -> Result(Option(identity.Member), String) {
  storage.read(
    db,
    members("WHERE session=?"),
    [sqlight.text(session)],
    decoder(),
  )
  |> result.map(fn(found) { list.first(found) |> option.from_result })
}

/// Trim and save the command that must pass before a child answers its parent.
/// Reject more than 4096 Unicode scalar values. An empty command clears it.
pub fn set_verifier(
  db: storage.Storage,
  session: String,
  command: String,
) -> Result(Nil, String) {
  use _ <- result.try(storage.permit(db, module, "set_verifier"))
  let command = string.trim(command)
  case text_scalars.length(command) <= 4096 {
    False -> Error("verifier is at most 4096 characters")
    True ->
      storage.write(db, "UPDATE session_family SET verifier=? WHERE session=?", [
        sqlight.text(command),
        sqlight.text(session),
      ])
  }
}

/// Read the child's effective workspace and verifier as `#(cwd, command)`.
/// Return `None` when no nonempty verifier is recorded.
pub fn verifier(
  db: storage.Storage,
  session: String,
) -> Result(Option(#(String, String)), String) {
  storage.read(
    db,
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

/// List a parent's children in creation order, including closed children.
pub fn children(
  db: storage.Storage,
  parent: String,
) -> Result(List(identity.Member), String) {
  use _ <- result.try(storage.permit(db, module, "children"))
  storage.read(
    db,
    members("WHERE parent=? ORDER BY created_at"),
    [sqlight.text(parent)],
    decoder(),
  )
}

/// Read whether a child or peer is closed. A missing session returns an error.
pub fn closed(db: storage.Storage, session: String) -> Result(Bool, String) {
  case member(db, session) {
    Ok(Some(member)) -> Ok(member.closed)
    Ok(None) ->
      storage.snapshot(db, fn(connection) {
        store.one(
          connection,
          "SELECT peer_closed_at IS NOT NULL FROM sessions WHERE id=?",
          [sqlight.text(session)],
          decode.field(0, decode.int, decode.success),
          "session not found",
        )
        |> result.map(fn(value) { value == 1 })
      })
    Error(error) -> Error(error)
  }
}

/// Resolve a local address relative to `caller`: "parent", a session ID, or
/// the name of a child, a sibling, or the parent, searched in that order.
/// Return an error for an unresolved address. It turns a name into another
/// session's ID, so it is gated under `Sessions`.
pub fn resolve(
  db: storage.Storage,
  caller: String,
  to: String,
) -> Result(identity.Address, String) {
  use _ <- result.try(storage.permit(db, module, "resolve"))
  resolved(db, caller, to)
}

fn resolved(
  db: storage.Storage,
  caller: String,
  to: String,
) -> Result(identity.Address, String) {
  storage.snapshot(db, fn(connection) {
    use me <- result.try(
      rows(connection, members("WHERE session=?"), [sqlight.text(caller)]),
    )
    let parent = case me {
      [member] -> Some(member.parent)
      _ -> None
    }
    use by_id <- result.try(
      store.rows(
        connection,
        "SELECT s.id,COALESCE(f.name,NULLIF(s.name,''),s.title) FROM sessions s LEFT JOIN session_family f ON f.session=s.id WHERE s.id=?",
        [sqlight.text(to)],
        {
          use id <- decode.field(0, decode.string)
          use name <- decode.field(1, decode.string)
          decode.success(Address(id, name))
        },
      ),
    )
    case to, parent, by_id {
      "parent", None, _ -> Error("this session has no parent; it is a root")
      "parent", Some(id), _ -> Ok(Address(id, parent_name(connection, id)))
      _, _, [address] -> Ok(address)
      _, _, _ -> {
        use children <- result.try(
          rows(connection, members("WHERE parent=? AND name=?"), [
            sqlight.text(caller),
            sqlight.text(to),
          ]),
        )
        use siblings <- result.try(case parent {
          None -> Ok([])
          Some(id) ->
            rows(
              connection,
              members("WHERE parent=? AND name=? AND session<>?"),
              [sqlight.text(id), sqlight.text(to), sqlight.text(caller)],
            )
        })
        let up = case parent {
          Some(id) ->
            case parent_name(connection, id) == to {
              True -> [Address(id, to)]
              False -> []
            }
          None -> []
        }
        case
          list.map(list.append(children, siblings), fn(member) {
            Address(member.session, member.name)
          })
          |> list.append(up)
        {
          [address, ..] -> Ok(address)
          [] ->
            Error(
              "no agent named '"
              <> to
              <> "' among your children, siblings, or parent; mail sessions outside your family by id",
            )
        }
      }
    }
  })
}

/// The session on another daemon, named by its ID `to`, that wrote to
/// `caller`. The daemon owns mail storage, so it supplies this lookup.
pub type Correspondents =
  fn(String, String) -> Result(Option(identity.Stub), String)

/// Resolve a local address, then the caller's relatives and correspondents on
/// other daemons: a stub a move left (`family_remote`) or a session that wrote
/// from there, which `correspondents` finds. Return the local address or the
/// destination daemon identity and host. Gated under `Sessions`, as
/// `resolve` is.
pub fn locate(
  db: storage.Storage,
  caller: String,
  to: String,
  correspondents: Correspondents,
) -> Result(identity.Destination, String) {
  use _ <- result.try(storage.permit(db, module, "locate"))
  case resolved(db, caller, to) {
    Ok(address) -> Ok(Here(address))
    Error(reason) ->
      case remote_stub(db, caller, to, correspondents) {
        Ok(Some(stub)) ->
          Ok(There(Address(stub.member, stub.name), stub.peer, stub.host))
        _ -> Error(reason)
      }
  }
}

/// Look up a remote relative by "parent" or a stub's name or ID, then a
/// correspondent by the ID of a session that wrote to `caller`. Return `None`
/// when no matching remote address is recorded. Gated under `Sessions`, as
/// `resolve` is.
pub fn remote(
  db: storage.Storage,
  caller: String,
  to: String,
  correspondents: Correspondents,
) -> Result(Option(identity.Stub), String) {
  use _ <- result.try(storage.permit(db, module, "remote"))
  remote_stub(db, caller, to, correspondents)
}

fn remote_stub(
  db: storage.Storage,
  caller: String,
  to: String,
  correspondents: Correspondents,
) -> Result(Option(identity.Stub), String) {
  let stub = {
    use member <- decode.field(0, decode.string)
    use relation <- decode.field(1, decode.string)
    use name <- decode.field(2, decode.string)
    use peer <- decode.field(3, decode.string)
    use host <- decode.field(4, decode.string)
    decode.success(Stub(member, relation, name, peer, host))
  }
  storage.read(
    db,
    "SELECT member,relation,name,peer,host FROM family_remote WHERE session=?1 AND (member=?2 OR (?2='parent' AND relation='parent') OR name=?2) LIMIT 1",
    [sqlight.text(caller), sqlight.text(to)],
    stub,
  )
  |> result.try(fn(found) {
    case found {
      [relative, ..] -> Ok(Some(relative))
      [] -> correspondents(caller, to)
    }
  })
}

/// Return the family display name, or a root session's name or title.
/// This is display metadata, not a stable identifier.
pub fn name_of(db: storage.Storage, session: String) -> String {
  storage.snapshot(db, fn(connection) { parent_name(connection, session) })
}

/// A parent's name as its children say it: its own family name, or when it
/// is a root the name it was given or its title.
fn parent_name(connection: sqlight.Connection, id: String) -> String {
  store.rows(
    connection,
    "SELECT COALESCE(f.name,NULLIF(s.name,''),s.title) FROM sessions s LEFT JOIN session_family f ON f.session=s.id WHERE s.id=?",
    [sqlight.text(id)],
    decode.field(0, decode.string, decode.success),
  )
  |> result.map(fn(found) { list.first(found) |> result.unwrap("parent") })
  |> result.unwrap("parent")
}
