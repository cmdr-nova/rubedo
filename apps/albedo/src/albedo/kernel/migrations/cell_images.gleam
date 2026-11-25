//// Existing migration of inline cell screenshots into shared image payloads.

import albedo/generated/sql/kernel/cell_storage_sql
import albedo/generated/sql/kernel/migrations/cell_images_sql
import albedo/kernel/cell_codec
import albedo_file

import albedo/kernel as python
import albedo_sdk/images
import albedo_sdk/storage as handle
import albedo_sdk/store
import albedo_sqlite/generated/sql/backup_sql
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import sqlight

/// The name the migrations table records this upgrade's completion under, and
/// its breaking record.
pub const name = "cell_images"

/// Move legacy inline cell screenshots into the shared image store. Each page
/// commits independently; an interrupted startup rechecks the remaining rows.
pub fn run(storage: store.Store, backup: String) -> Result(Int, String) {
  use tables <- result.try(
    store.reading(storage, cell_storage_sql.when_cells(db: _)),
  )
  case tables {
    [] -> Ok(0)
    _ -> migrate_existing_cells(storage, backup)
  }
}

fn migrate_existing_cells(
  storage: store.Store,
  backup: String,
) -> Result(Int, String) {
  use applied <- result.try(
    store.reading(storage, cell_images_sql.applied(db: _)),
  )
  case applied {
    [] -> migrate_image_pages(storage, backup, 0, 0)
    _ -> Ok(0)
  }
}

fn migrate_image_pages(
  storage: store.Store,
  backup: String,
  after: Int,
  moved: Int,
) -> Result(Int, String) {
  let page =
    store.query(storage, fn(db) {
      use rows <- result.try(cell_images_sql.legacy_image_page(db:, after:))
      case rows {
        [] ->
          cell_images_sql.record_applied(db:)
          |> result.replace(#(0, None))
        _ -> {
          use _ <- result.try(
            case
              moved == 0
              && list.any(rows, fn(row) {
                cell_codec.has_inline_image(row.payload)
              })
            {
              True -> backup_before_migration(db, backup)
              False -> Ok(Nil)
            },
          )
          use count <- result.try(
            store.transaction(db, fn() {
              list.try_fold(rows, 0, fn(count, row) {
                case cell_codec.has_inline_image(row.payload) {
                  False -> Ok(count)
                  True -> {
                    use decoded <- result.try(
                      cell_codec.unpack(row.payload, fn(_) { Error(Nil) })
                      |> result.replace_error("invalid legacy cell image"),
                    )
                    case decoded {
                      Ok(outcome) -> {
                        use stored <- result.try(images.store_images(
                          handle.host(storage),
                          db,
                          outcome.images,
                        ))
                        use _ <- result.try(
                          cell_images_sql.rewrite_image_payload(
                            db:,
                            payload: Some(
                              cell_codec.pack(Ok(
                                python.Outcome(..outcome, images: stored),
                              )),
                            ),
                            row_id: row.row_id,
                          ),
                        )
                        Ok(count + 1)
                      }
                      Error(_) -> Error("invalid legacy cell result")
                    }
                  }
                }
              })
            }),
          )
          let assert Ok(last) = list.last(rows)
          Ok(#(count, Some(last.row_id)))
        }
      }
    })
  case page {
    Error(error) -> Error("cell image migration failed: " <> error)
    Ok(#(count, Some(last))) ->
      migrate_image_pages(storage, backup, last, moved + count)
    Ok(#(_, None)) -> Ok(moved)
  }
}

fn backup_before_migration(
  db: sqlight.Connection,
  path: String,
) -> Result(Nil, String) {
  albedo_file.ensure_parent(path)
  case albedo_file.is_regular(path) {
    True -> Ok(Nil)
    False -> backup_sql.vacuum_into(db:, path:)
  }
}
