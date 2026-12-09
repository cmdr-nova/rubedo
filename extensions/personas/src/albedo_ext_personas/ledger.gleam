//// Connection-level persistence of the local persona catalog.

import albedo_ext_personas/generated/sql/ledger_sql
import albedo_sdk/follow
import albedo_sdk/personas.{
  type Definition, type Error, type Metadata, Definition, Invalid, NotFound,
  Storage,
}
import albedo_sdk/storage
import albedo_sqlite
import gleam/bool
import gleam/json
import gleam/list
import gleam/option.{type Option}
import gleam/result
import sqlight

pub const tables = [
  "persona_heads",
  "persona_definitions",
  "persona_file_baselines",
]

pub type Reader {
  Reader(
    list_metadata: fn(String) -> Result(List(Metadata), Error),
    get: fn(String, String) -> Result(Definition, Error),
  )
}

pub fn reader(db: storage.Storage) -> Reader {
  Reader(
    list_metadata: fn(workspace) {
      storage.snapshot(db, list_metadata(_, workspace))
    },
    get: fn(workspace, id) { storage.snapshot(db, get(_, workspace, id)) },
  )
}

fn definition(raw: String) -> Result(Definition, Error) {
  json.parse(raw, personas.definition_decoder())
  |> result.replace_error(Storage("invalid persona definition"))
}

pub fn get_exact(
  db: sqlight.Connection,
  workspace: String,
  id: String,
) -> Result(Definition, Error) {
  use raw <- result.try(
    ledger_sql.get_exact(db:, workspace:, id:)
    |> result.map_error(Storage)
    |> albedo_sqlite.first(missing: NotFound),
  )
  definition(raw)
}

pub fn get(
  db: sqlight.Connection,
  workspace: String,
  id: String,
) -> Result(Definition, Error) {
  case get_exact(db, workspace, id) {
    Error(NotFound) if workspace != "" -> get_exact(db, "", id)
    other -> other
  }
}

pub fn list_metadata(
  db: sqlight.Connection,
  workspace: String,
) -> Result(List(Metadata), Error) {
  use items <- result.try(
    ledger_sql.list_metadata(db:, workspace:)
    |> result.map_error(Storage),
  )
  use items <- result.try(
    list.try_map(items, fn(raw) {
      json.parse(raw, personas.metadata_decoder())
      |> result.replace_error(Storage("invalid persona metadata"))
    }),
  )
  case list.length(items) > 200 {
    True -> Error(Invalid("persona catalog exceeds 200 visible items"))
    False -> Ok(items)
  }
}

/// Internal head lookup includes archived entries for monotonic revisions.
pub fn head(
  db: sqlight.Connection,
  workspace: String,
  id: String,
) -> Result(Definition, Error) {
  use row <- result.try(
    ledger_sql.head(db:, workspace:, id:)
    |> result.map_error(Storage)
    |> albedo_sqlite.first(missing: NotFound),
  )
  use value <- result.map(definition(row.definition))
  Definition(..value, archived: row.archived == 1)
}

/// The writer owns the compare-and-swap check and this version insertion together.
pub fn save(
  db: sqlight.Connection,
  d: Definition,
) -> Result(Definition, Error) {
  let previous = head(db, d.workspace, d.id)
  use revision <- result.try(case previous {
    Ok(p) -> Ok(p.revision)
    Error(NotFound) -> Ok(0)
    Error(e) -> Error(e)
  })
  case previous {
    Ok(p) if !p.archived -> {
      case Definition(..d, revision: p.revision) == p {
        True -> Ok(p)
        False -> insert(db, d, revision + 1)
      }
    }
    _ -> insert(db, d, revision + 1)
  }
}

fn insert(
  db: sqlight.Connection,
  original: Definition,
  revision: Int,
) -> Result(Definition, Error) {
  let definition = Definition(..original, revision: revision, archived: False)
  storage.transaction(db, fn() {
    use _ <- result.try(ledger_sql.insert_definition(
      db:,
      workspace: definition.workspace,
      id: definition.id,
      revision: definition.revision,
      definition: json.to_string(personas.encode(definition)),
      metadata: json.to_string(
        personas.encode_metadata(personas.metadata(definition)),
      ),
    ))
    use _ <- result.try(ledger_sql.upsert_head(
      db:,
      workspace: definition.workspace,
      id: definition.id,
      revision: definition.revision,
    ))
    Ok(definition)
  })
  |> result.map_error(Storage)
}

pub fn archive(
  db: sqlight.Connection,
  workspace: String,
  id: String,
) -> Result(Nil, Error) {
  ledger_sql.archive(db:, workspace:, id:)
  |> result.map_error(Storage)
}

/// Both the immutable revision and import baseline commit together.
pub fn import_file(
  db: sqlight.Connection,
  definition: Definition,
) -> Result(Definition, String) {
  storage.transaction(db, fn() {
    use saved <- result.try(
      save(db, definition) |> result.map_error(personas.error_message),
    )
    use _ <- result.try(ledger_sql.set_baseline(
      db:,
      workspace: saved.workspace,
      id: saved.id,
      revision: saved.revision,
      source: saved.source,
    ))
    Ok(saved)
  })
}

pub fn baseline(
  db: sqlight.Connection,
  workspace: String,
  id: String,
) -> Result(Option(#(Int, String)), String) {
  ledger_sql.baseline(db:, workspace:, id:)
  |> albedo_sqlite.optional_first
  |> result.map(option.map(_, fn(row) { #(row.revision, row.source) }))
}

pub fn follow(
  context: follow.Context,
  change: follow.Change,
) -> Result(Nil, String) {
  case change {
    follow.WorktreeRemoved(workspace, path, _) ->
      forget_workspace(context.db, workspace, path)
    follow.Forked(..) | follow.Truncated(..) | follow.WorktreeCreated -> Ok(Nil)
  }
}

fn forget_workspace(
  db: sqlight.Connection,
  workspace: String,
  path: String,
) -> Result(Nil, String) {
  use <- bool.guard(workspace == "" && path == "", Ok(Nil))
  use tables <- result.try(ledger_sql.find_catalog_tables(db:))
  use _ <- result.try(case list.contains(tables, "persona_file_baselines") {
    True -> ledger_sql.delete_workspace_baselines(db:, workspace:, path:)
    False -> Ok(Nil)
  })
  use _ <- result.try(case list.contains(tables, "persona_heads") {
    True -> ledger_sql.delete_workspace_heads(db:, workspace:, path:)
    False -> Ok(Nil)
  })
  case list.contains(tables, "persona_definitions") {
    True -> ledger_sql.delete_workspace_definitions(db:, workspace:, path:)
    False -> Ok(Nil)
  }
}
