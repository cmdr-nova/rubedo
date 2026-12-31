//// How the transcript table holds its rows, for tests of what writes them.

import albedo/records/storage/transcript/compression
import albedo/support/store_fixture
import albedo_sdk/store
import albedo_sdk/transcript_codec
import albedo_sqlite
import gleam/bit_array
import gleam/dynamic/decode
import gleam/list
import gleam/option.{None, Some}

/// Checks that `raw_bytes` is the decoded size of every compressed row and of
/// no other, and answers the seqs of the compressed ones.
pub fn compressed(ledger: store.Store) -> List(Int) {
  let assert Ok(rows) =
    store_fixture.read(
      ledger,
      "SELECT seq,body,raw_bytes FROM transcript_contents ORDER BY seq",
      [],
      {
        use seq <- decode.field(0, decode.int)
        use payload <- decode.field(1, decode.bit_array)
        use raw_bytes <- decode.field(2, decode.optional(decode.int))
        decode.success(#(seq, payload, raw_bytes))
      },
    )
  list.filter_map(rows, fn(row) {
    let #(seq, payload, raw_bytes) = row
    let assert Ok(packed) = transcript_codec.stored_row(payload)
    case packed == payload {
      True -> {
        assert raw_bytes == None
        Error(Nil)
      }
      False -> {
        assert raw_bytes == Some(bit_array.byte_size(packed))
        Ok(seq)
      }
    }
  })
}

/// Compresses what `ledger` already holds, as a home from before compression
/// does once a person asks, and returns when it is done.
pub fn compress_old(ledger: store.Store) -> Nil {
  let assert Ok(_) =
    store.writing(ledger, albedo_sqlite.exec(
      "DROP TABLE IF EXISTS history_compression;
       DROP TABLE IF EXISTS history_compression_passes;
       DELETE FROM migrations WHERE name IN ('transcript_sharing','cell_packing')",
      on: _,
    ))
  let assert Ok(_) = compression.prepare(ledger)
  let assert Ok(_) = compression.choose(ledger, compression.Compress)
  compression.work(ledger, "")
}
