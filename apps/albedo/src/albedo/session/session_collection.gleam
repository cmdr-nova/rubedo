//// Bounded durable session selection. A page's membership, metadata and
//// family validator are read in one snapshot; live fields are
//// supplied separately by already running actors.

import albedo/generated/sql/session/session_collection_sql
import albedo/history/conversation
import albedo/refusal.{type Refusal}
import albedo/session/family
import albedo/session/session_lookup
import albedo/workspace/worktree
import albedo_sdk/session_info
import albedo_sdk/store
import albedo_sqlite/template.{type Predicate}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import sqlight

pub type Filter {
  Filter(
    roots: Bool,
    parent: Option(String),
    family: Option(String),
    workspace: Option(String),
    search: Option(String),
    archived: Option(Bool),
    acp: Option(Bool),
    worktree: Option(Bool),
    pinned: Option(Bool),
    children: Option(Bool),
    empty: Option(Bool),
    frequent: Bool,
    include_ids: Option(List(String)),
    exclude_ids: List(String),
  )
}

pub type Key =
  session_collection_sql.CollectionPageRow

/// Reconstruct a key from a collection cursor's wire fields.
pub fn key(id id: String, opens opens: Int, activity activity: Int) -> Key {
  session_collection_sql.CollectionPageRow(id:, opens:, activity:)
}

pub type Page {
  Page(
    items: List(conversation.CapturedInfo),
    next: Option(Key),
    family: Option(family.Facts),
  )
}

fn value_clause(
  value: Option(a),
  predicate: String,
  encode: fn(a) -> sqlight.Value,
) -> Predicate {
  case value {
    None -> #("", [])
    Some(value) -> #(predicate, [encode(value)])
  }
}

pub fn page(
  ledger: store.Store,
  filter: Filter,
  after: Option(Key),
  limit: Int,
) -> Result(Page, Refusal) {
  store.snapshot(ledger, fn(db) {
    use selected <- result.try(select_in(db, filter, after, limit))
    let #(rows, group) = selected
    let limit = int.clamp(limit, 1, 200)
    let shown = list.take(rows, limit)
    use items <- result.try(
      list.try_map(shown, fn(key) { conversation.capture_in(db, key.id) }),
    )
    Ok(Page(
      items,
      case list.length(rows) > limit {
        False -> None
        True -> list.last(shown) |> option.from_result
      },
      group,
    ))
  })
}

/// Membership is one query in one snapshot, never pages across mutable ranks.
/// Only identifiers are retained; metadata and live observations are not read.
pub fn ids(
  ledger: store.Store,
  filter: Filter,
) -> Result(List(String), Refusal) {
  store.snapshot(ledger, fn(db) {
    use selection <- result.try(filter_in(db, filter))
    let #(predicates, _) = selection
    session_collection_sql.filtered_ids(db:, predicates:)
    |> refusal.storage
  })
}

pub fn workspaces(
  ledger: store.Store,
  worktree: Option(Bool),
) -> Result(List(session_collection_sql.WorkspacesRow), String) {
  store.reading(ledger, fn(db) {
    session_collection_sql.workspaces(
      db:,
      predicates: worktree_predicates(worktree),
      importing: session_info.stage_name(session_info.Importing),
    )
  })
}

fn worktree_predicates(wanted: Option(Bool)) -> List(Predicate) {
  case wanted {
    None -> []
    Some(wanted) -> {
      let prefix = sqlight.text(worktree.base_dir() <> "/")
      [
        #(session_collection_sql.worktree_predicate, [
          prefix,
          prefix,
          sqlight.bool(wanted),
        ]),
      ]
    }
  }
}

// Optional predicates are composed here so an indexed parent or ID filter
// can drive the query directly. Parameter-guarded ORs force a session scan.
fn filter_in(
  db: sqlight.Connection,
  filter: Filter,
) -> Result(#(List(Predicate), Option(family.Facts)), Refusal) {
  use group <- result.try(case filter.family {
    None -> Ok(None)
    Some(id) -> {
      use _ <- result.try(session_lookup.info_in(db, id))
      family.capture_in(db, id) |> result.map(Some) |> refusal.storage
    }
  })
  use _ <- result.try(case filter.parent {
    None -> Ok(Nil)
    Some(id) -> session_lookup.info_in(db, id) |> result.replace(Nil)
  })
  let group_clause = case group {
    None -> #("", [])
    Some(group) -> #(session_collection_sql.family_predicate, [
      sqlight.text(group.root_id),
    ])
  }
  let roots_clause = case filter.roots {
    True -> #(session_collection_sql.roots_predicate, [])
    False -> #("", [])
  }
  let search = case filter.search {
    None -> #("", [])
    Some(text) -> #(session_collection_sql.search_predicate, [
      sqlight.text(text),
      sqlight.text(text),
      sqlight.text(text),
      sqlight.text(text),
    ])
  }
  let ids = fn(values) {
    sqlight.text(json.to_string(json.array(values, json.string)))
  }
  let include =
    value_clause(
      filter.include_ids,
      session_collection_sql.include_predicate,
      ids,
    )
  let exclude = case filter.exclude_ids {
    [] -> #("", [])
    values -> #(session_collection_sql.exclude_predicate, [
      ids(values),
    ])
  }
  let clauses = [
    #(session_collection_sql.visible_stage_predicate, [
      sqlight.text(session_info.stage_name(session_info.Importing)),
    ]),
    roots_clause,
    group_clause,
    value_clause(
      filter.parent,
      session_collection_sql.parent_predicate,
      sqlight.text,
    ),
    value_clause(
      filter.workspace,
      session_collection_sql.workspace_predicate,
      sqlight.text,
    ),
    search,
    value_clause(
      filter.archived,
      session_collection_sql.archived_predicate,
      sqlight.bool,
    ),
    value_clause(filter.acp, session_collection_sql.acp_predicate, sqlight.bool),
    value_clause(
      filter.pinned,
      session_collection_sql.pinned_predicate,
      sqlight.bool,
    ),
    value_clause(
      filter.children,
      session_collection_sql.children_predicate,
      sqlight.bool,
    ),
    value_clause(
      filter.empty,
      session_collection_sql.empty_predicate,
      sqlight.bool,
    ),
    include,
    exclude,
  ]
  Ok(#(
    list.filter(clauses, fn(clause) { clause.0 != "" })
      |> list.append(worktree_predicates(filter.worktree)),
    group,
  ))
}

fn select_in(
  db: sqlight.Connection,
  filter: Filter,
  after: Option(Key),
  limit: Int,
) -> Result(#(List(Key), Option(family.Facts)), Refusal) {
  let limit = int.clamp(limit, 1, 200) + 1
  use selection <- result.try(filter_in(db, filter))
  let #(predicates, group) = selection
  let cursor = case after, filter.frequent {
    None, _ -> []
    Some(key), False -> [
      #(session_collection_sql.recent_cursor, [
        sqlight.int(key.activity),
        sqlight.int(key.activity),
        sqlight.text(key.id),
      ]),
    ]
    Some(key), True -> [
      #(session_collection_sql.frequent_cursor, [
        sqlight.int(key.opens),
        sqlight.int(key.opens),
        sqlight.int(key.activity),
        sqlight.int(key.activity),
        sqlight.text(key.id),
      ]),
    ]
  }
  let predicates = list.append(predicates, cursor)
  let select = case filter.frequent {
    True -> session_collection_sql.filtered_frequent
    False -> session_collection_sql.filtered_recent
  }
  select(db, predicates, limit)
  |> refusal.storage
  |> result.map(fn(rows) { #(rows, group) })
}
