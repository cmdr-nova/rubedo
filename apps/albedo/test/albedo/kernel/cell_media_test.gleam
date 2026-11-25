import albedo/kernel as python
import albedo/kernel/blobs
import albedo/kernel/cell_media
import albedo/kernel/frame
import albedo/kernel/journal
import albedo/storage/core_store
import albedo/support/store_fixture
import albedo_model as types
import albedo_sdk/storage
import albedo_sdk/store
import gleam/dynamic/decode
import gleam/json
import gleam/option.{None}
import gleam/result

pub fn a_large_host_clip_resolves_only_for_its_own_unfinished_cell_test() -> Nil {
  let assert Ok(db) = store_fixture.start(":memory:", core_store.tables())
  let scope = storage.host(db)
  let assert Ok(Nil) = journal.initialise(scope)
  let assert Ok(cell) = journal.begin(scope, "owner", "pass")
  let size = 9 * 1024 * 1024
  let audio = <<
    "RIFF":utf8,
    { size + 36 }:little-size(32),
    "WAVEfmt ":utf8,
    16:little-size(32),
    1:little-size(16),
    1:little-size(16),
    8000:little-size(32),
    16_000:little-size(32),
    2:little-size(16),
    16:little-size(16),
    "data":utf8,
    size:little-size(32),
    0:size(
      size
      * 8
    ),
  >>
  assert result.is_error(cell_media.stage(db, "owner", cell, audio))
  let assert Ok(Nil) = journal.mark_started(scope, cell, None)
  assert result.is_error(cell_media.stage(db, "other", cell, audio))
  let assert Ok(media) = cell_media.stage(db, "owner", cell, audio)
  assert media.bytes == size + 44
  assert result.is_error(cell_media.read(db, "other", cell, media.id))
  assert result.is_error(cell_media.read(db, "owner", "wrong-cell", media.id))

  let marker = json.object([#("host_media", json.string(media.id))])
  let assert Ok(body) =
    json.object([
      #("type", json.string("done")),
      #("id", json.string(cell)),
      #("status", json.string("ok")),
      #("output", json.string("")),
      #("value", json.string("")),
      #("truncated", json.bool(False)),
      #("images", json.preprocessed_array([marker, marker])),
    ])
    |> json.to_string
    |> json.parse(decode.dynamic)
  let #(resolved, _) =
    blobs.resolve(blobs.new(), frame.read(body), fn(cell, receipt) {
      cell_media.read(db, "owner", cell, receipt)
    })
  let assert Ok(outcome) = decode.run(resolved.body, python.outcome_decoder())
  let assert [image] = outcome.images
  assert types.image_meta(image) == #("audio/wav", 0, 0, size + 44)
  let assert [_] = outcome.image_errors
  let assert Ok(Nil) = journal.finish(scope, cell, Error(python.Lost))
  assert result.is_error(cell_media.read(db, "owner", cell, media.id))
  store.close(db)
}
