//// Stored image payload reads and transaction-scoped payload writes.
////
//// A transcript row keeps an image's hash and metadata. Its decoded bytes live
//// in `images`, stored once by content hash. Retention, release, and history
//// elision stay with the daemon, which also runs every statement on the table
//// (`core_tables.Images`).

import albedo_bytes/digest
import albedo_model as types
import albedo_sdk/capability
import albedo_sdk/core_tables.{Bytes, Text}
import albedo_sdk/image_codec
import albedo_sdk/storage
import gleam/bit_array
import gleam/list
import gleam/option.{Some}
import gleam/result
import sqlight

fn rows(ledger: storage.Storage) -> core_tables.Images {
  storage.core(ledger).images
}

/// Fetch each payload in a separate snapshot. Do not call inside a store callback.
pub fn reader(ledger: storage.Storage) -> fn(String) -> Result(String, Nil) {
  case storage.permit(ledger, "albedo_sdk/images", "reader") {
    Ok(Nil) -> fn(hash) {
      storage.snapshot(ledger, fn(db) { payload_in(ledger, db, hash) })
    }
    Error(_) -> fn(_) { Error(Nil) }
  }
}

/// Fetch a stored payload as base64 on the caller's connection.
pub fn read_in(
  ledger: storage.Storage,
  db: sqlight.Connection,
  hash: String,
) -> Result(String, Nil) {
  use _ <- result.try(
    storage.require_host(ledger, "images.read_in")
    |> result.replace_error(Nil),
  )
  payload_in(ledger, db, hash)
}

fn payload_in(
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
  use _ <- result.try(
    storage.reads_any_session_or_bound(ledger, capability.History)
    |> result.replace_error(Nil),
  )
  case types.image_data(image) {
    types.InlineData(data) -> image_codec.decode_legacy_base64(data)
    types.StoredData(hash:, read:, ..) ->
      case read() |> result.try(image_codec.decode_legacy_base64) {
        Ok(bytes) -> Ok(bytes)
        Error(_) ->
          case storage.permit(ledger, "albedo_sdk/images", "reader") {
            Ok(Nil) -> stored_bytes(ledger, hash)
            Error(_) -> Error(Nil)
          }
      }
    types.HeldData(_) -> Error(Nil)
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
  use _ <- result.try(storage.require_host(ledger, "images.store_images"))
  let #(stored, blobs) =
    image_codec.externalize(types.ToolOutput("", "", values), fn(_) {
      Error(Nil)
    })
  use _ <- result.try(insert(ledger, db, blobs))
  case stored {
    types.ToolOutput(_, _, stored_values) -> Ok(stored_values)
    _ -> Error("unexpected externalized image container")
  }
}

/// Insert `#(hash, base64)` payloads on the caller's connection. A payload
/// already stored under its hash is kept. Live writes and the legacy
/// transcript migration share this insertion.
pub fn insert(
  ledger: storage.Storage,
  db: sqlight.Connection,
  blobs: List(#(String, String)),
) -> Result(Nil, String) {
  use _ <- result.try(storage.require_host(ledger, "images.insert"))
  use _ <- result.try(list.try_each(blobs, validate_blob))
  rows(ledger).insert(db, blobs)
}

fn validate_blob(blob: #(String, String)) -> Result(Nil, String) {
  let #(hash, data) = blob
  use _ <- result.try(case is_lower_hex_64(hash) {
    True -> Ok(Nil)
    False -> Error("image blob hash must be 64-character lowercase hex")
  })
  use raw <- result.try(
    bit_array.base64_decode(data)
    |> result.replace_error(
      "image blob payload must be canonical padded base64",
    ),
  )
  use _ <- result.try(
    case data != "" && bit_array.base64_encode(raw, True) == data {
      True -> Ok(Nil)
      False -> Error("image blob payload must be canonical padded base64")
    },
  )
  let actual = digest.hex(digest.sha256(<<data:utf8>>))
  case actual == hash {
    True -> Ok(Nil)
    False ->
      Error("image blob hash mismatch: expected " <> actual <> ", got " <> hash)
  }
}

fn is_lower_hex_64(value: String) -> Bool {
  let bits = <<value:utf8>>
  bit_array.byte_size(bits) == 64 && all_lower_hex(bits)
}

fn all_lower_hex(bits: BitArray) -> Bool {
  case bits {
    <<>> -> True
    <<byte, rest:bits>>
      if byte >= 0x30 && byte <= 0x39 || byte >= 0x61 && byte <= 0x66
    -> all_lower_hex(rest)
    _ -> False
  }
}
