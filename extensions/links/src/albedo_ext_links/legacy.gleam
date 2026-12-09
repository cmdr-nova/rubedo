//// Reconcile explicit worktree memberships written by older daemons.

import albedo_ext_links/generated/sql/ledger_sql
import albedo_ext_links/generated/sql/legacy_sql
import albedo_sdk/worktree.{type Origins}
import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string
import sqlight

pub fn reconcile(
  db: sqlight.Connection,
  origins: Origins,
) -> Result(Int, String) {
  // Followers also run for quarantined extensions.
  use tables <- result.try(legacy_sql.is_installed(db: db))
  case tables {
    [] -> Ok(0)
    _ -> reconcile_installed(db, origins)
  }
}

fn reconcile_installed(
  db: sqlight.Connection,
  origins: Origins,
) -> Result(Int, String) {
  use rows <- result.try(legacy_sql.memberships(db: db))
  let groups =
    rows
    |> list.group(fn(row) { row.grp })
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
  let claims = count_claims(partitions)
  use _ <- result.try(legacy_sql.clear_conflicts(db: db))
  list.try_fold(partitions, 0, fn(count, partition) {
    reconcile_partition(db, claims, count, partition)
  })
}

fn count_claims(
  partitions: List(
    #(
      List(String),
      List(#(List(String), List(#(legacy_sql.MembershipsRow, String)))),
    ),
  ),
) -> Dict(String, Int) {
  list.fold(partitions, dict.new(), fn(claims, partition) {
    case partition.0 {
      [_] | [] -> claims
      members ->
        list.fold(members, claims, fn(claims, member) {
          dict.upsert(claims, member, fn(count) { option.unwrap(count, 0) + 1 })
        })
    }
  })
}

fn reconcile_partition(
  db: sqlight.Connection,
  claims: Dict(String, Int),
  count: Int,
  partition: #(
    List(String),
    List(#(List(String), List(#(legacy_sql.MembershipsRow, String)))),
  ),
) -> Result(Int, String) {
  let #(members, equivalent) = partition
  let rows = list.flat_map(equivalent, fn(group) { group.1 })
  let aliases = list.filter(rows, fn(entry) { entry.0.workspace != entry.1 })
  use <- bool.guard(when: list.is_empty(aliases), return: Ok(count))
  let conflicts =
    list.length(members) > 1
    && list.any(members, fn(member) {
      dict.get(claims, member) |> result.unwrap(0) > 1
    })
  case conflicts {
    True ->
      list.try_each(aliases, fn(entry) {
        legacy_sql.record_conflict(
          db: db,
          workspace: Some(entry.0.workspace),
          origin: entry.1,
        )
      })
      |> result.replace(count)
    False ->
      rewrite(db, members, rows)
      |> result.replace(count + list.length(aliases))
  }
}

fn rewrite(
  db: sqlight.Connection,
  members: List(String),
  rows: List(#(legacy_sql.MembershipsRow, String)),
) -> Result(Nil, String) {
  use _ <- result.try(
    list.try_each(rows, fn(entry) {
      ledger_sql.delete_group_member(db: db, member: entry.0.workspace)
    }),
  )
  case members, rows {
    [_, _, ..], [first, ..] -> {
      let group =
        list.fold(rows, first.0.grp, fn(group, entry) {
          int.min(group, entry.0.grp)
        })
      let dates =
        list.fold(rows, dict.new(), fn(dates, entry) {
          dict.upsert(dates, entry.1, earliest_date(_, entry.0.linked_at))
        })
      list.try_each(dict.to_list(dates), fn(entry) {
        // A preexisting singleton may already own this key. Keep the outer
        // statements free of conflict clauses so revision triggers can replace.
        use _ <- result.try(legacy_sql.update_membership(
          db: db,
          grp: group,
          linked_at: entry.1,
          workspace: entry.0,
        ))
        legacy_sql.insert_membership(
          db: db,
          workspace: entry.0,
          grp: group,
          linked_at: entry.1,
        )
      })
    }
    _, _ -> Ok(Nil)
  }
}

fn earliest_date(previous: Option(String), linked_at: String) -> String {
  case previous {
    Some(earlier) ->
      case string.compare(earlier, linked_at) {
        order.Lt -> earlier
        _ -> linked_at
      }
    None -> linked_at
  }
}
