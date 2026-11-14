//// Stored image payload reads and transaction-scoped payload writes.
////
//// A transcript row keeps an image's hash and metadata. Its decoded bytes live
//// in `images`, stored once by content hash. Retention, release, and history
//// elision stay with the daemon.

import albedo/harness/sdk/store
import albedo/openai_api/types
import gleam/dynamic/decode
import gleam/list
import gleam/result
import sqlight

/// Fetch each payload in a separate snapshot. Do not call inside a store callback.
pub fn reader(ledger: store.Store) -> fn(String) -> Result(String, Nil) {
  fn(hash) { store.snapshot(ledger, fn(db) { read(db, hash) }) }
}

/// Fetch a stored payload on the caller's connection.
pub fn read(db: sqlight.Connection, hash: String) -> Result(String, Nil) {
  // Older databases can hold TEXT rows until their startup migration completes.
  case
    store.rows(
      db,
      "SELECT data FROM images WHERE hash=? AND typeof(data)='text'",
      [sqlight.text(hash)],
      decode.field(0, decode.string, decode.success),
    )
  {
    Ok([data]) -> Ok(data)
    Ok([]) ->
      case
        store.rows(
          db,
          "SELECT data FROM images WHERE hash=? AND typeof(data)='blob'",
          [sqlight.text(hash)],
          decode.field(0, decode.bit_array, decode.success),
        )
      {
        Ok([data]) -> Ok(encode_base64(data))
        _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

/// Decode an inline or stored image. Do not call inside a store callback.
pub fn bytes(ledger: store.Store, image: types.Image) -> Result(BitArray, Nil) {
  case types.image_data(image) {
    types.InlineData(data) -> decode_legacy_base64(data)
    types.StoredData(hash: hash, ..) -> stored_bytes(ledger, hash)
  }
}

fn stored_bytes(ledger: store.Store, hash: String) -> Result(BitArray, Nil) {
  store.snapshot(ledger, fn(db) {
    case
      store.rows(
        db,
        "SELECT data FROM images WHERE hash=? AND typeof(data)='blob'",
        [sqlight.text(hash)],
        decode.field(0, decode.bit_array, decode.success),
      )
    {
      Ok([data]) -> Ok(data)
      _ -> read(db, hash) |> result.try(decode_legacy_base64)
    }
  })
}

/// Store inline images, such as a cell's, on the caller's connection,
/// preserving its transaction. The returned references acquire their live
/// reader when their row is loaded.
pub fn store_images(
  db: sqlight.Connection,
  values: List(types.Image),
) -> Result(List(types.Image), String) {
  let #(stored, blobs) =
    split(types.ToolOutput("", "", values), fn(_) { Error(Nil) })
  use _ <- result.try(insert(db, blobs))
  let assert types.ToolOutput(_, _, values) = stored
  Ok(values)
}

/// Insert `#(hash, base64)` payloads on the caller's connection. A payload
/// already stored under its hash is kept. Live writes and the legacy
/// transcript migration share this insertion.
pub fn insert(
  db: sqlight.Connection,
  blobs: List(#(String, String)),
) -> Result(Nil, String) {
  list.try_each(blobs, fn(blob) {
    store.run(db, "INSERT OR IGNORE INTO images(hash,data) VALUES(?,?)", [
      sqlight.text(blob.0),
      sqlight.blob(decode_base64(blob.1)),
    ])
  })
}

@external(erlang, "albedo_image_codec", "externalize")
fn split(
  input: types.Input,
  read: fn(String) -> Result(String, Nil),
) -> #(types.Input, List(#(String, String)))

@external(erlang, "base64", "decode")
fn decode_base64(data: String) -> BitArray

@external(erlang, "albedo_image_codec", "encode_base64")
fn encode_base64(data: BitArray) -> String

@external(erlang, "albedo_image_codec", "decode_legacy_base64")
fn decode_legacy_base64(data: String) -> Result(BitArray, Nil)
