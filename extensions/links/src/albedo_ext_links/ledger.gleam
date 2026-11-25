//// Membership captures and conditional commits share the daemon's durable owner.
//// Revision triggers track the groups changed by these guarded mutations.

import albedo_ext_links/generated/sql/ledger_sql
import albedo_ext_links/legacy
import albedo_sdk/generated/sql/links_sql
import albedo_sdk/storage
import albedo_sdk/worktree.{type Origins}
import albedo_sqlite
import albedo_web/etag
import gleam/int
import gleam/list
import gleam/option.{None, Some}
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
    use _ <- result.try(links_sql.create_workspace_links(db:))
    ledger_sql.initialise_schema(db: db)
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
  use conflict <- result.try(
    ledger_sql.canonical(db: db, root: root)
    |> albedo_sqlite.optional_first
    |> result.map_error(Storage),
  )
  case conflict {
    Some(row) -> Error(MigrationConflict(row.workspace, row.origin))
    None -> Ok(root)
  }
}

fn metadata(
  db: sqlight.Connection,
  workspace: String,
) -> Result(Group, String) {
  use revision <- result.try(
    ledger_sql.read_link_revision(db: db, workspace: workspace)
    |> albedo_sqlite.first(missing: "links revision missing"),
  )
  use groups <- result.try(ledger_sql.read_workspace_group(
    db: db,
    workspace: workspace,
  ))
  use total <- result.try(
    ledger_sql.count_group_members(db: db, workspace: workspace)
    |> albedo_sqlite.first(missing: "links count missing"),
  )
  let id = case groups {
    [group, ..] -> "group-" <> int.to_string(group)
    [] -> "singleton-" <> { etag.strong(workspace) |> string.replace("\"", "") }
  }
  Ok(Group(workspace, [], revision, total, id))
}

fn capture(db: sqlight.Connection, workspace: String) -> Result(Group, String) {
  use group <- result.try(metadata(db, workspace))
  use linked <- result.try(links_sql.linked_workspaces(db:, root: workspace))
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
        ledger_sql.page(
          db: db,
          workspace: workspace,
          limit: limit,
          offset: offset,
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
        ledger_sql.read_merge_groups(db: db, workspace: workspace, other: other)
        |> result.map_error(Storage),
      )
      use target <- result.try(case groups {
        [first, ..] -> Ok(first)
        [] -> {
          ledger_sql.next_group_id(db: db)
          |> albedo_sqlite.first(missing: "links group missing")
          |> result.map_error(Storage)
        }
      })
      use _ <- result.try(
        list.try_each(list.drop(groups, 1), fn(old) {
          ledger_sql.move_group_members(db: db, target: target, old: old)
          |> result.map_error(Storage)
        }),
      )
      use _ <- result.try(
        list.try_each([workspace, other], fn(member) {
          ledger_sql.insert_group_member(
            db: db,
            member: Some(member),
            target: target,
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
        ledger_sql.delete_group_member(db: db, member: member)
        |> result.map_error(Storage),
      )
      use _ <- result.try(
        ledger_sql.delete_singleton_groups(db: db)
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
