//// Stored image payload reads and transaction-scoped payload writes.
////
//// A transcript row keeps an image's hash and metadata. Its decoded bytes live
//// in `images`, stored once by content hash. Retention, release, and history
//// elision stay with the daemon, which also runs every statement on the table
//// (`core_tables.Images`).

import albedo/harness/sdk/core_tables.{Bytes, Text}
import albedo/harness/sdk/image_codec
import albedo/harness/sdk/storage
import albedo_model as types
import gleam/option.{Some}
import gleam/result
import sqlight

fn rows(ledger: storage.Storage) -> core_tables.Images {
  storage.core(ledger).images
}

/// Fetch each payload in a separate snapshot. Do not call inside a store callback.
pub fn reader(ledger: storage.Storage) -> fn(String) -> Result(String, Nil) {
  fn(hash) { storage.snapshot(ledger, fn(db) { read_in(ledger, db, hash) }) }
}

/// Fetch a stored payload as base64 on the caller's connection.
pub fn read_in(
  ledger: storage.Storage,
  db: sqlight.Connection,
  hash: String,
) -> Result(String, Nil) {
  case rows(ledger).payload(db, hash) {
    Ok(Some(Text(data))) -> Ok(data)
    Ok(Some(Bytes(data))) -> Ok(image_codec.encode_base64(data))
    _ -> Error(Nil)
  }
}

/// Decode an inline or stored image. Do not call inside a store callback.
pub fn bytes(
  ledger: storage.Storage,
  image: types.Image,
) -> Result(BitArray, Nil) {
  case types.image_data(image) {
    types.InlineData(data) -> image_codec.decode_legacy_base64(data)
    types.StoredData(hash: hash, ..) -> stored_bytes(ledger, hash)
  }
}

fn stored_bytes(
  ledger: storage.Storage,
  hash: String,
) -> Result(BitArray, Nil) {
  storage.snapshot(ledger, fn(db) {
    case rows(ledger).payload(db, hash) {
      Ok(Some(Bytes(data))) -> Ok(data)
      Ok(Some(Text(data))) -> image_codec.decode_legacy_base64(data)
      _ -> Error(Nil)
    }
  })
}

/// Store inline images, such as a cell's, on the caller's connection,
/// preserving its transaction. The returned references acquire their live
/// reader when their row is loaded.
pub fn store_images(
  ledger: storage.Storage,
  db: sqlight.Connection,
  values: List(types.Image),
) -> Result(List(types.Image), String) {
  let #(stored, blobs) =
    image_codec.externalize(types.ToolOutput("", "", values), fn(_) {
      Error(Nil)
    })
  use _ <- result.try(insert(ledger, db, blobs))
  let assert types.ToolOutput(_, _, values) = stored
  Ok(values)
}

/// Insert `#(hash, base64)` payloads on the caller's connection. A payload
/// already stored under its hash is kept. Live writes and the legacy
/// transcript migration share this insertion.
pub fn insert(
  ledger: storage.Storage,
  db: sqlight.Connection,
  blobs: List(#(String, String)),
) -> Result(Nil, String) {
  rows(ledger).insert(db, blobs)
}
