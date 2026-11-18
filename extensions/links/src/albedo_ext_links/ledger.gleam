//// Membership captures and conditional commits share the daemon's durable owner.
//// Revision triggers track the groups changed by these guarded mutations.

import albedo_ext_links/legacy
import albedo_sdk/links
import albedo_sdk/storage
import albedo_sdk/worktree.{type Origins}
import albedo_web/etag
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import sqlight

pub type Failure {
  PageChanged
  Changed
  AlreadyLinked
  MemberNotLinked
  MigrationConflict(String, String)
  Storage(String)
}

pub type Group {
  Group(
    workspace: String,
    members: List(String),
    revision: Int,
    total: Int,
    id: String,
  )
}

/// The tables links keeps: the groups `sdk/links` creates and
/// reads, and the revisions that version them.
pub const tables = [
  "workspace_links", "link_revision_clock", "link_revisions",
  "link_migration_conflicts",
]

pub fn initialise(handle: storage.Storage) -> Result(Nil, String) {
  storage.query(handle, fn(db) {
    use _ <- result.try(links.apply(db))
    storage.exec(
      db,
      "CREATE TABLE IF NOT EXISTS link_migration_conflicts (workspace TEXT PRIMARY KEY, origin TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS link_revision_clock (id INTEGER PRIMARY KEY CHECK(id=1), value INTEGER NOT NULL); INSERT OR IGNORE INTO link_revision_clock VALUES(1,1); CREATE TABLE IF NOT EXISTS link_revisions (workspace TEXT PRIMARY KEY, revision INTEGER NOT NULL);
CREATE TRIGGER IF NOT EXISTS link_revision_insert AFTER INSERT ON workspace_links BEGIN UPDATE link_revision_clock SET value=value+1 WHERE id=1; INSERT OR REPLACE INTO link_revisions SELECT workspace,(SELECT value FROM link_revision_clock WHERE id=1) FROM workspace_links WHERE grp=NEW.grp; END;
CREATE TRIGGER IF NOT EXISTS link_revision_update AFTER UPDATE OF grp ON workspace_links BEGIN UPDATE link_revision_clock SET value=value+1 WHERE id=1; INSERT OR REPLACE INTO link_revisions SELECT workspace,(SELECT value FROM link_revision_clock WHERE id=1) FROM workspace_links WHERE grp IN (OLD.grp,NEW.grp); END;
CREATE TRIGGER IF NOT EXISTS link_revision_delete AFTER DELETE ON workspace_links BEGIN UPDATE link_revision_clock SET value=value+1 WHERE id=1; INSERT OR REPLACE INTO link_revisions SELECT workspace,(SELECT value FROM link_revision_clock WHERE id=1) FROM workspace_links WHERE grp=OLD.grp; INSERT OR REPLACE INTO link_revisions VALUES(OLD.workspace,(SELECT value FROM link_revision_clock WHERE id=1)); END;",
    )
  })
}

pub fn migrate(
  handle: storage.Storage,
  origins: Origins,
) -> Result(Int, String) {
  storage.query(handle, fn(db) {
    storage.transaction(db, fn() { legacy.reconcile(db, origins) })
  })
}

fn canonical(
  db: sqlight.Connection,
  origins: Origins,
  workspace: String,
) -> Result(String, Failure) {
  let root = origins.origin(db, workspace)
  use conflicts <- result.try(
    storage.rows(
      db,
      "SELECT conflict.workspace, conflict.origin
     FROM link_migration_conflicts AS conflict
     JOIN workspace_links AS alias ON alias.workspace=conflict.workspace
     LEFT JOIN workspace_links AS origin ON origin.workspace=conflict.origin
     WHERE conflict.origin=?1 OR alias.grp=(SELECT grp FROM workspace_links WHERE workspace=?1)
       OR origin.grp=(SELECT grp FROM workspace_links WHERE workspace=?1)
     ORDER BY conflict.workspace",
      [sqlight.text(root)],
      {
        use alias <- decode.field(0, decode.string)
        use origin <- decode.field(1, decode.string)
        decode.success(#(alias, origin))
      },
    )
    |> result.map_error(Storage),
  )
  case list.first(conflicts) {
    Ok(#(alias, origin)) -> Error(MigrationConflict(alias, origin))
    Error(Nil) -> Ok(root)
  }
}

fn metadata(
  db: sqlight.Connection,
  workspace: String,
) -> Result(Group, String) {
  use revision <- result.try(storage.one(
    db,
    "SELECT coalesce((SELECT revision FROM link_revisions WHERE workspace=?),1)",
    [sqlight.text(workspace)],
    decode.field(0, decode.int, decode.success),
    "links revision missing",
  ))
  use groups <- result.try(storage.rows(
    db,
    "SELECT grp FROM workspace_links WHERE workspace=?",
    [sqlight.text(workspace)],
    decode.field(0, decode.int, decode.success),
  ))
  use total <- result.try(storage.one(
    db,
    "SELECT max(1,(SELECT count(*) FROM workspace_links WHERE grp=(SELECT grp FROM workspace_links WHERE workspace=?)))",
    [sqlight.text(workspace)],
    decode.field(0, decode.int, decode.success),
    "links count missing",
  ))
  let id = case groups {
    [group, ..] -> "group-" <> int.to_string(group)
    [] -> "singleton-" <> { etag.strong(workspace) |> string.replace("\"", "") }
  }
  Ok(Group(workspace, [], revision, total, id))
}

fn capture(db: sqlight.Connection, workspace: String) -> Result(Group, String) {
  use group <- result.try(metadata(db, workspace))
  use linked <- result.try(storage.rows(
    db,
    "SELECT workspace FROM workspace_links WHERE workspace<>?1 AND grp=(SELECT grp FROM workspace_links WHERE workspace=?1) ORDER BY linked_at,workspace",
    [sqlight.text(workspace)],
    decode.field(0, decode.string, decode.success),
  ))
  Ok(Group(..group, members: [workspace, ..linked]))
}

pub fn read(
  handle: storage.Storage,
  origins: Origins,
  workspace: String,
) -> Result(Group, Failure) {
  storage.snapshot(handle, fn(db) {
    use root <- result.try(canonical(db, origins, workspace))
    metadata(db, root) |> result.map_error(Storage)
  })
}

/// Reads the bounded page and its metadata in one snapshot.
pub fn page(
  handle: storage.Storage,
  origins: Origins,
  workspace: String,
  observed: Group,
  offset: Int,
  limit: Int,
) -> Result(Group, Failure) {
  storage.snapshot(handle, fn(db) {
    use workspace <- result.try(canonical(db, origins, workspace))
    use group <- result.try(
      metadata(db, workspace) |> result.map_error(Storage),
    )
    use _ <- result.try(case etag(group) == etag(observed) && offset >= 0 {
      True -> Ok(Nil)
      False -> Error(PageChanged)
    })
    use members <- result.try(case group.total {
      1 -> Ok(list.drop([workspace], offset) |> list.take(limit))
      _ -> {
        storage.rows(
          db,
          "SELECT workspace FROM workspace_links WHERE grp=(SELECT grp FROM workspace_links WHERE workspace=?1) ORDER BY workspace=?1 DESC,linked_at,workspace LIMIT ?2 OFFSET ?3",
          [sqlight.text(workspace), sqlight.int(limit), sqlight.int(offset)],
          decode.field(0, decode.string, decode.success),
        )
        |> result.map_error(Storage)
      }
    })
    Ok(Group(..group, members: members))
  })
}

pub fn etag(group: Group) -> String {
  let workspace = etag.strong(group.workspace) |> string.replace("\"", "")
  "\"links-" <> workspace <> "-" <> int.to_string(group.revision) <> "\""
}

pub fn merge(
  handle: storage.Storage,
  origins: Origins,
  workspace: String,
  observed: String,
  other: String,
  other_observed: String,
) -> Result(#(Group, Group, Group), Failure) {
  storage.query(handle, fn(db) {
    storage.transaction_with(db, Storage, fn() {
      use workspace <- result.try(canonical(db, origins, workspace))
      use own <- result.try(capture(db, workspace) |> result.map_error(Storage))
      use other <- result.try(canonical(db, origins, other))
      use theirs <- result.try(capture(db, other) |> result.map_error(Storage))
      use _ <- result.try(
        case etag(own) == observed && etag(theirs) == other_observed {
          True -> Ok(Nil)
          False -> Error(Changed)
        },
      )
      use _ <- result.try(
        case workspace == other || list.contains(own.members, other) {
          True -> Error(AlreadyLinked)
          False -> Ok(Nil)
        },
      )
      use groups <- result.try(
        storage.rows(
          db,
          "SELECT grp FROM workspace_links WHERE workspace IN (?,?) ORDER BY workspace=? DESC",
          [
            sqlight.text(workspace),
            sqlight.text(other),
            sqlight.text(workspace),
          ],
          decode.field(0, decode.int, decode.success),
        )
        |> result.map_error(Storage),
      )
      use target <- result.try(case groups {
        [first, ..] -> Ok(first)
        [] -> {
          storage.one(
            db,
            "SELECT coalesce(max(grp),0)+1 FROM workspace_links",
            [],
            decode.field(0, decode.int, decode.success),
            "links group missing",
          )
          |> result.map_error(Storage)
        }
      })
      use _ <- result.try(
        list.try_each(list.drop(groups, 1), fn(old) {
          storage.run(db, "UPDATE workspace_links SET grp=? WHERE grp=?", [
            sqlight.int(target),
            sqlight.int(old),
          ])
          |> result.map_error(Storage)
        }),
      )
      use _ <- result.try(
        list.try_each([workspace, other], fn(member) {
          storage.run(
            db,
            "INSERT INTO workspace_links(workspace,grp) VALUES(?,?) ON CONFLICT(workspace) DO NOTHING",
            [sqlight.text(member), sqlight.int(target)],
          )
          |> result.map_error(Storage)
        }),
      )
      use changed <- result.try(
        capture(db, workspace) |> result.map_error(Storage),
      )
      Ok(#(own, theirs, changed))
    })
  })
}

pub fn unlink(
  handle: storage.Storage,
  origins: Origins,
  workspace: String,
  observed: String,
  member: String,
) -> Result(#(Group, Group, String), Failure) {
  storage.query(handle, fn(db) {
    storage.transaction_with(db, Storage, fn() {
      use workspace <- result.try(canonical(db, origins, workspace))
      use own <- result.try(capture(db, workspace) |> result.map_error(Storage))
      use _ <- result.try(case etag(own) == observed {
        True -> Ok(Nil)
        False -> Error(Changed)
      })
      let member = origins.origin(db, member)
      use _ <- result.try(
        case
          list.length(own.members) > 1 && list.contains(own.members, member)
        {
          True -> Ok(Nil)
          False -> Error(MemberNotLinked)
        },
      )
      use _ <- result.try(
        storage.run(db, "DELETE FROM workspace_links WHERE workspace=?", [
          sqlight.text(member),
        ])
        |> result.map_error(Storage),
      )
      use _ <- result.try(
        storage.run(
          db,
          "DELETE FROM workspace_links WHERE grp IN (SELECT grp FROM workspace_links GROUP BY grp HAVING count(*)<2)",
          [],
        )
        |> result.map_error(Storage),
      )
      use changed <- result.try(
        capture(db, workspace) |> result.map_error(Storage),
      )
      Ok(#(own, changed, member))
    })
  })
}

pub fn group_id(group: Group) -> String {
  group.id
}
