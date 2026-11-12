//// Stored image observations and transaction-scoped payload writes.
//// The daemon remains the owner of blob storage and retention.

import albedo/daemon/images
import albedo/daemon/store
import albedo/openai_api/types
import sqlight

/// Fetch each payload in a separate snapshot. Do not call inside a store callback.
pub fn reader(ledger: store.Store) -> fn(String) -> Result(String, Nil) {
  images.reader(ledger)
}

/// Decode an inline or stored image. Do not call inside a store callback.
pub fn bytes(ledger: store.Store, image: types.Image) -> Result(BitArray, Nil) {
  images.bytes(ledger, image)
}

/// Store payloads on the caller's connection, preserving its transaction.
pub fn store_images(
  db: sqlight.Connection,
  values: List(types.Image),
) -> Result(List(types.Image), String) {
  images.store_images(db, values)
}
