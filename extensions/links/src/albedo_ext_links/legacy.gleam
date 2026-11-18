//// Reconcile explicit worktree memberships written by older daemons.

import albedo_sdk/storage
import albedo_sdk/worktree.{type Origins}
import gleam/dict
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/order
import gleam/result
import gleam/string
import sqlight

type Membership {
  Membership(workspace: String, group: Int, linked_at: String)
}

pub fn reconcile(
  db: sqlight.Connection,
  origins: Origins,
) -> Result(Int, String) {
  // Followers also run for quarantined extensions.
  use tables <- result.try(storage.rows(
    db,
    "SELECT name FROM sqlite_schema WHERE type='table' AND name='link_migration_conflicts'",
    [],
    decode.field(0, decode.string, decode.success),
  ))
  case tables {
    [] -> Ok(0)
    _ -> reconcile_installed(db, origins)
  }
}

fn reconcile_installed(
  db: sqlight.Connection,
  origins: Origins,
) -> Result(Int, String) {
  use rows <- result.try(
    storage.rows(
      db,
      "SELECT workspace,grp,linked_at FROM workspace_links ORDER BY grp,linked_at,workspace",
      [],
      {
        use workspace <- decode.field(0, decode.string)
        use group <- decode.field(1, decode.int)
        use linked_at <- decode.field(2, decode.string)
        decode.success(Membership(workspace, group, linked_at))
      },
    ),
  )
  let groups =
    rows
    |> list.group(fn(row) { row.group })
    |> dict.values
    |> list.map(fn(members) {
      let resolved =
        list.map(members, fn(row) { #(row, origins.origin(db, row.workspace)) })
      let projected =
        list.map(resolved, fn(entry) { entry.1 })
        |> list.unique
        |> list.sort(string.compare)
      #(projected, resolved)
    })
  // Equivalent projections keep the same peers and may share a stored group.
  // A singleton projection contributes no relationship.
  let partitions =
    list.group(groups, fn(group) { group.0 })
    |> dict.to_list
    |> list.sort(fn(left, right) {
      int.compare(list.length(left.0), list.length(right.0))
    })
  let claims =
    list.fold(partitions, dict.new(), fn(claims, partition) {
      case partition.0 {
        [_] | [] -> claims
        members ->
          list.fold(members, claims, fn(claims, member) {
            dict.upsert(claims, member, fn(count) {
              case count {
                None -> 1
                Some(count) -> count + 1
              }
            })
          })
      }
    })
  use _ <- result.try(storage.exec(db, "DELETE FROM link_migration_conflicts"))
  list.try_fold(partitions, 0, fn(count, partition) {
    let #(members, equivalent) = partition
    let rows = list.flat_map(equivalent, fn(group) { group.1 })
    let aliases = list.filter(rows, fn(entry) { entry.0.workspace != entry.1 })
    case aliases {
      [] -> Ok(count)
      _ -> {
        let conflicts =
          list.length(members) > 1
          && list.any(members, fn(member) {
            dict.get(claims, member) |> result.unwrap(0) > 1
          })
        case conflicts {
          True ->
            list.try_each(aliases, fn(entry) {
              storage.run(
                db,
                "INSERT INTO link_migration_conflicts(workspace,origin) VALUES(?,?)",
                [sqlight.text(entry.0.workspace), sqlight.text(entry.1)],
              )
            })
            |> result.map(fn(_) { count })
          False ->
            rewrite(db, members, rows)
            |> result.map(fn(_) { count + list.length(aliases) })
        }
      }
    }
  })
}

fn rewrite(
  db: sqlight.Connection,
  members: List(String),
  rows: List(#(Membership, String)),
) -> Result(Nil, String) {
  use _ <- result.try(
    list.try_each(rows, fn(entry) {
      storage.run(db, "DELETE FROM workspace_links WHERE workspace=?", [
        sqlight.text(entry.0.workspace),
      ])
    }),
  )
  case members, rows {
    [_, _, ..], [first, ..] -> {
      let group =
        list.fold(rows, first.0.group, fn(group, entry) {
          int.min(group, entry.0.group)
        })
      let dates =
        list.fold(rows, dict.new(), fn(dates, entry) {
          let linked_at = entry.0.linked_at
          dict.upsert(dates, entry.1, fn(previous) {
            case previous {
              Some(earlier) ->
                case string.compare(earlier, linked_at) {
                  order.Lt -> earlier
                  _ -> linked_at
                }
              None -> linked_at
            }
          })
        })
      list.try_each(dict.to_list(dates), fn(entry) {
        // A preexisting singleton may already own this key. Keep the outer
        // statements free of conflict clauses so revision triggers can replace.
        use _ <- result.try(
          storage.run(
            db,
            "UPDATE workspace_links SET grp=?1,linked_at=min(linked_at,?2) WHERE workspace=?3",
            [sqlight.int(group), sqlight.text(entry.1), sqlight.text(entry.0)],
          ),
        )
        storage.run(
          db,
          "INSERT INTO workspace_links(workspace,grp,linked_at)
           SELECT ?1,?2,?3 WHERE NOT EXISTS (SELECT 1 FROM workspace_links WHERE workspace=?1)",
          [sqlight.text(entry.0), sqlight.int(group), sqlight.text(entry.1)],
        )
      })
    }
    _, _ -> Ok(Nil)
  }
}
