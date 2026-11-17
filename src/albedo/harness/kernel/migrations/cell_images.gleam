//// Existing migration of inline cell screenshots into shared image payloads.

import albedo/harness/kernel/cell_codec
import albedo_file

import albedo/harness/kernel as python
import albedo/harness/sdk/images
import albedo/harness/sdk/storage as handle
import albedo/harness/sdk/store
import gleam/dynamic/decode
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
  use tables <- result.try(store.read(
    storage,
    "SELECT 1 FROM sqlite_master WHERE type='table' AND name='cells'",
    [],
    decode.dynamic,
  ))
  case tables {
    [] -> Ok(0)
    _ -> migrate_existing_cells(storage, backup)
  }
}

fn migrate_existing_cells(
  storage: store.Store,
  backup: String,
) -> Result(Int, String) {
  use applied <- result.try(store.read(
    storage,
    "SELECT 1 FROM migrations WHERE name='cell_images'",
    [],
    decode.dynamic,
  ))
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
      use rows <- result.try(
        store.rows(
          db,
          "SELECT rowid,payload FROM cells WHERE rowid>? AND payload IS NOT NULL AND instr(payload,CAST('image' AS BLOB))>0 ORDER BY rowid LIMIT 16",
          [sqlight.int(after)],
          {
            use rowid <- decode.field(0, decode.int)
            use payload <- decode.field(1, decode.bit_array)
            decode.success(#(rowid, payload))
          },
        ),
      )
      case rows {
        [] ->
          store.run(
            db,
            "INSERT OR IGNORE INTO migrations(name,applied_at) VALUES('cell_images',unixepoch())",
            [],
          )
          |> result.replace(#(0, None))
        _ -> {
          use _ <- result.try(
            case
              moved == 0
              && list.any(rows, fn(row) { cell_codec.has_inline_image(row.1) })
            {
              True -> backup_before_migration(db, backup)
              False -> Ok(Nil)
            },
          )
          use count <- result.try(
            store.transaction(db, fn() {
              list.try_fold(rows, 0, fn(count, row) {
                case cell_codec.has_inline_image(row.1) {
                  False -> Ok(count)
                  True -> {
                    use decoded <- result.try(
                      cell_codec.unpack(row.1, fn(_) { Error(Nil) })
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
                          store.run(
                            db,
                            "UPDATE cells SET payload=? WHERE rowid=?",
                            [
                              sqlight.blob(
                                cell_codec.pack(Ok(
                                  python.Outcome(..outcome, images: stored),
                                )),
                              ),
                              sqlight.int(row.0),
                            ],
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
          Ok(#(count, Some(last.0)))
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
    False -> store.run(db, "VACUUM INTO ?", [sqlight.text(path)])
  }
}
