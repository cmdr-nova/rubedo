//// receipts survive a daemon restart until the cell finishes or the hold expires.

import albedo/generated/sql/kernel/journal_sql
import albedo_bytes/ids
import albedo_clock
import albedo_image
import albedo_model as types
import albedo_sdk/host
import albedo_sdk/store
import albedo_sqlite
import gleam/bool
import gleam/result

const session_limit = 67_108_864

const cell_limit = 4

const lifetime_ms = 7_200_000

pub fn stage(
  owner: store.Store,
  session: String,
  cell: String,
  payload: BitArray,
) -> Result(host.MediaReceipt, String) {
  use info <- result.try(
    albedo_image.inspect_media_bytes(payload, types.max_clip_bytes)
    |> result.replace_error(
      "albedo can't read this as a complete image or clip",
    ),
  )
  use <- bool.guard(
    info.bytes > types.max_bytes(info.mime_type),
    Error("this file is too big for albedo to show"),
  )
  let receipt = ids.random_hex(16)
  let now = albedo_clock.system_ms()
  use _ <- result.map(
    store.query(owner, fn(db) {
      store.transaction(db, fn() {
        use _ <- result.try(journal_sql.expire_media(db:, now:))
        journal_sql.stage_media(
          db:,
          receipt:,
          session:,
          cell:,
          payload:,
          expires_at: now + lifetime_ms,
          cell_limit:,
          bytes_limit: session_limit,
        )
        |> albedo_sqlite.first(
          missing: "the cell isn't running or has no room for more media",
        )
      })
    }),
  )
  host.MediaReceipt(
    receipt,
    info.mime_type,
    info.width,
    info.height,
    info.bytes,
  )
}

pub fn read(
  owner: store.Store,
  session: String,
  cell: String,
  receipt: String,
) -> Result(BitArray, String) {
  let now = albedo_clock.system_ms()
  store.reading(owner, journal_sql.read_media(
    db: _,
    session:,
    cell:,
    receipt:,
    now:,
  ))
  |> albedo_sqlite.first(
    missing: "that media is no longer available to this cell. show it again",
  )
}
