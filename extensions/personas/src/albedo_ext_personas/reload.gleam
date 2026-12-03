//// Explicit source reload; filesystem work never runs on the store writer.

import albedo_bytes/scalars as text_scalars
import albedo_ext_personas/catalog
import albedo_ext_personas/ledger
import albedo_ext_personas/parser
import albedo_sdk/http_api as api
import albedo_sdk/personas
import albedo_sdk/storage as store
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import sqlight

pub type Conflict {
  Conflict(id: String, workspace: String, message: String)
}

pub type FileError {
  FileError(path: String, message: String)
}

pub type Outcome {
  Outcome(
    imported: List(personas.Metadata),
    unchanged: List(String),
    conflicts: List(Conflict),
    errors: List(FileError),
  )
}

type Applied {
  Imported(personas.Metadata)
  Unchanged
  Diverged
}

type Observation {
  Observation(
    head: Result(personas.Definition, personas.Error),
    baseline: Option(#(Int, String)),
  )
}

/// Personal means this daemon's ALBEDO_HOME, never the process user's other home.
pub fn run(
  db: store.Storage,
  home: String,
  workspace: String,
) -> Result(Outcome, personas.Error) {
  use files <- result.try(
    parser.scan(home, workspace) |> result.map_error(personas.Invalid),
  )
  // Reserve escaped maximum metadata and diagnostics before committing any file.
  // Paths and scopes are counted exactly; body/instructions never enter the report.
  let budget =
    list.fold(files, 128, fn(size, file) {
      let #(scope, path) = case file {
        parser.File(scope, path) -> #(scope, path)
        parser.DirectoryError(path, _) -> #("", path)
      }
      size
      + 4096
      + api.encoded_size(
        json.object([
          #("workspace", json.string(scope)),
          #("path", json.string(path)),
        ]),
      )
    })
  case budget > api.response_limit - 128 {
    True ->
      Error(personas.Invalid(
        "persona reload report exceeds encoded response budget",
      ))
    False -> {
      use outcome <- result.try(
        list.try_fold(files, Outcome([], [], [], []), fn(outcome, file) {
          case file {
            parser.DirectoryError(path, message) ->
              Ok(add_error(outcome, path, message))
            parser.File(scope, path) -> {
              let observed = case parser.file_id(path) {
                Ok(id) ->
                  store.snapshot(db, fn(connection) {
                    observe(connection, scope, id)
                  })
                Error(message) -> Error(message)
              }
              let parsed = {
                use definition <- result.try(parser.load(home, scope, path))
                use _ <- result.try(catalog.validate(definition))
                Ok(definition)
              }
              case parsed {
                Error(message) -> Ok(add_error(outcome, path, message))
                Ok(definition) -> {
                  use applied <- result.try(
                    store.query(db, fn(connection) {
                      apply(connection, definition, observed)
                    })
                    |> result.map_error(personas.Storage),
                  )
                  case applied {
                    Imported(item) ->
                      Ok(
                        Outcome(..outcome, imported: [item, ..outcome.imported]),
                      )
                    Unchanged ->
                      Ok(
                        Outcome(..outcome, unchanged: [
                          definition.id,
                          ..outcome.unchanged
                        ]),
                      )
                    Diverged ->
                      Ok(
                        Outcome(..outcome, conflicts: [
                          Conflict(
                            definition.id,
                            definition.workspace,
                            "catalog changed since file import; resolve with an explicit conditional import",
                          ),
                          ..outcome.conflicts
                        ]),
                      )
                  }
                }
              }
            }
          }
        }),
      )
      Ok(Outcome(
        list.reverse(outcome.imported),
        list.reverse(outcome.unchanged),
        list.reverse(outcome.conflicts),
        list.reverse(outcome.errors),
      ))
    }
  }
}

fn add_error(outcome: Outcome, path: String, message: String) -> Outcome {
  let prefix = text_scalars.take(message, 256)
  let message = case prefix == message {
    True -> prefix
    False -> prefix <> "…"
  }
  Outcome(..outcome, errors: [FileError(path, message), ..outcome.errors])
}

fn observe(
  db: sqlight.Connection,
  workspace: String,
  id: String,
) -> Result(Observation, String) {
  use baseline <- result.try(ledger.baseline(db, workspace, id))
  Ok(Observation(ledger.head(db, workspace, id), baseline))
}

fn apply(
  db: sqlight.Connection,
  definition: personas.Definition,
  observed: Result(Observation, String),
) -> Result(Applied, String) {
  use observed <- result.try(observed)
  use current <- result.try(observe(db, definition.workspace, definition.id))
  case current == observed {
    False -> Ok(Diverged)
    True -> apply_current(db, definition, current)
  }
}

fn apply_current(
  db: sqlight.Connection,
  definition: personas.Definition,
  observation: Observation,
) -> Result(Applied, String) {
  case observation.head {
    Error(personas.NotFound) ->
      ledger.import_file(db, definition)
      |> result.map(fn(saved) { Imported(personas.metadata(saved)) })
    Error(error) -> Error(personas.error_message(error))
    Ok(current) if current.archived -> Ok(Unchanged)
    Ok(current) -> {
      case observation.baseline {
        Some(#(revision, source))
          if revision == current.revision && source == definition.source
        -> {
          case
            personas.Definition(..definition, revision: current.revision)
            == current
          {
            True -> Ok(Unchanged)
            False ->
              ledger.import_file(db, definition)
              |> result.map(fn(saved) { Imported(personas.metadata(saved)) })
          }
        }
        Some(_) | None -> Ok(Diverged)
      }
    }
  }
}
