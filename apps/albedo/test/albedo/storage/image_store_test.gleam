/// Image deduplication and legacy migration need database fixtures absent from E2E.
import albedo/history/conversation
import albedo/runtime
import albedo/session/family
import albedo/storage/images as stored_images
import albedo/storage/migrations/image_store
import albedo_clock
import albedo_model as types
import albedo_sdk/compaction
import albedo_sdk/image
import albedo_sdk/image_codec
import albedo_sdk/images
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import gleam/dynamic/decode
import gleam/list
import gleam/option.{None, Some}
import gleeunit/should
import sqlight

const png = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAADCAIAAAA2iEnWAAAAAElFTkSuQmCC"

@external(erlang, "albedo_runtime_test_support", "temporary_database")
fn temporary_database() -> String

@external(erlang, "albedo_runtime_test_support", "cleanup")
fn cleanup(path: String) -> Nil

@external(erlang, "albedo_image_store_test_support", "legacy_payload")
fn legacy_payload(text: String, data: String) -> BitArray

@external(erlang, "albedo_image_store_test_support", "exists")
fn exists(path: String) -> Bool

@external(erlang, "albedo_image_store_test_support", "legacy_fingerprint")
fn old_fingerprint(source: String, text: String, data: String) -> String

fn fingerprint(value: a) -> String {
  compaction.fingerprint(value)
}

fn test_image() -> types.Image {
  let assert Ok(value) = image.validate("image/png", png, 2, 3, 45)
  value
}

fn session(id: String) -> conversation.Info {
  session_info.Info(
    id,
    "new session",
    "/tmp",
    "provider",
    "model",
    types.Responses,
    session_info.Idle,
    None,
    None,
    False,
    None,
  )
}

fn ledger() -> #(String, store.Store) {
  let path = temporary_database()
  let assert Ok(host) = runtime.start(path)
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  #(path, ledger)
}

fn count(ledger: store.Store, sql: String) -> Int {
  let assert Ok([n]) =
    store.query(ledger, fn(db) {
      sqlight.query(sql, db, [], decode.field(0, decode.int, decode.success))
    })
  n
}

fn inputs() -> List(types.Input) {
  [
    types.UserImage("look", [test_image()]),
    types.ToolOutput("call", "rendered", [test_image(), test_image()]),
  ]
}

fn loaded(ledger: store.Store, id: String) -> List(types.Input) {
  let assert Ok(entries) = conversation.load_entries(ledger, id)
  list.map(entries, fn(entry) { entry.input })
}

pub fn commit_keeps_one_payload_and_rows_load_references_test() -> Nil {
  let #(path, ledger) = ledger()
  let assert Ok(_) = conversation.create(ledger, session("s"))
  let assert Ok(_) =
    conversation.commit(ledger, "s", inputs(), session_info.Idle)

  count(ledger, "SELECT count(*) FROM images") |> should.equal(1)
  count(ledger, "SELECT count(*) FROM images WHERE typeof(data)='blob'")
  |> should.equal(1)
  count(ledger, "SELECT length(data) FROM images") |> should.equal(45)
  count(
    ledger,
    "SELECT count(*) FROM transcript WHERE instr(payload,CAST('"
      <> png
      <> "' AS BLOB))>0",
  )
  |> should.equal(0)

  let assert [types.UserImage("look", [first]), types.ToolOutput(_, _, [_, _])] =
    loaded(ledger, "s")
  let assert types.StoredData(_, size, read) = types.image_data(first)
  size |> should.equal(60)
  read() |> should.equal(Ok(png))
  types.image_meta(first) |> should.equal(#("image/png", 2, 3, 45))
  cleanup(path)
}

pub fn deleting_a_session_releases_only_unshared_payloads_test() -> Nil {
  let #(path, ledger) = ledger()
  let assert Ok(_) = family.initialise(ledger)
  let assert Ok(_) = conversation.create(ledger, session("a"))
  let assert Ok(_) = conversation.create(ledger, session("b"))
  let assert Ok(_) =
    conversation.commit(ledger, "a", inputs(), session_info.Idle)
  let assert Ok(_) =
    conversation.commit(ledger, "b", inputs(), session_info.Idle)

  let assert Ok(first) = conversation.capture(ledger, "a")
  let assert Ok(claim) =
    family.claim_deletion(
      ledger,
      family.DeletionRequest(
        "a",
        first.configuration.revision,
        first.family.revision,
        False,
      ),
      "delete-a",
      albedo_clock.monotonic_ms() + 5000,
    )
  let assert Ok(_) = conversation.delete_claimed(ledger, "a", claim, [])
  count(ledger, "SELECT count(*) FROM images") |> should.equal(1)
  let assert [types.UserImage(_, [kept]), ..] = loaded(ledger, "b")
  let assert types.StoredData(read: read, ..) = types.image_data(kept)
  read() |> should.equal(Ok(png))

  let assert Ok(second) = conversation.capture(ledger, "b")
  let assert Ok(claim) =
    family.claim_deletion(
      ledger,
      family.DeletionRequest(
        "b",
        second.configuration.revision,
        second.family.revision,
        False,
      ),
      "delete-b",
      albedo_clock.monotonic_ms() + 5000,
    )
  let assert Ok(_) = conversation.delete_claimed(ledger, "b", claim, [])
  count(ledger, "SELECT count(*) FROM images") |> should.equal(0)
  cleanup(path)
}

pub fn migration_moves_legacy_payloads_once_after_a_backup_test() -> Nil {
  let #(path, ledger) = ledger()
  let assert Ok(_) = conversation.create(ledger, session("s"))
  let assert Ok(_) =
    store.query(ledger, fn(db) {
      sqlight.query(
        "INSERT INTO transcript(session,payload) VALUES('s',?)",
        db,
        [sqlight.blob(legacy_payload("old", png))],
        decode.dynamic,
      )
    })
  let assert [types.UserImage("old", [before])] = loaded(ledger, "s")
  types.image_data(before) |> should.equal(types.InlineData(png))

  let backup = path <> ".backup/before.sqlite"
  image_store.run(ledger, backup) |> should.equal(Ok(1))
  exists(backup) |> should.be_true
  let assert [types.UserImage("old", [after])] = loaded(ledger, "s")
  let assert types.StoredData(read: read, ..) = types.image_data(after)
  read() |> should.equal(Ok(png))
  image_store.run(ledger, backup) |> should.equal(Ok(0))
  cleanup(path)
}

pub fn migration_converts_text_images_without_changing_references_test() -> Nil {
  let #(path, ledger) = ledger()
  let assert Ok(_) = conversation.create(ledger, session("s"))
  let assert Ok(_) =
    conversation.commit(
      ledger,
      "s",
      [types.UserImage("look", [test_image()])],
      session_info.Idle,
    )
  let assert [types.UserImage(_, [image])] = loaded(ledger, "s")
  let assert types.StoredData(hash, _, _) = types.image_data(image)
  let assert Ok(_) =
    store.write(ledger, "UPDATE images SET data=? WHERE hash=?", [
      sqlight.text(png),
      sqlight.text(hash),
    ])
  count(ledger, "SELECT count(*) FROM images WHERE typeof(data)='text'")
  |> should.equal(1)
  images.reader(storage.host(ledger))(hash) |> should.equal(Ok(png))

  let backup = path <> ".backup/before-blob.sqlite"
  image_store.run(ledger, backup) |> should.equal(Ok(0))
  exists(backup) |> should.be_true
  count(ledger, "SELECT count(*) FROM images WHERE typeof(data)='blob'")
  |> should.equal(1)
  count(ledger, "SELECT length(data) FROM images") |> should.equal(45)
  let assert [types.UserImage(_, [migrated])] = loaded(ledger, "s")
  let assert types.StoredData(migrated_hash, _, read) =
    types.image_data(migrated)
  migrated_hash |> should.equal(hash)
  read() |> should.equal(Ok(png))
  image_store.run(ledger, backup) |> should.equal(Ok(0))
  cleanup(path)
}

pub fn failed_backup_keeps_text_images_untouched_test() -> Nil {
  let #(path, ledger) = ledger()
  let assert Ok(_) = conversation.create(ledger, session("s"))
  let assert Ok(_) =
    conversation.commit(
      ledger,
      "s",
      [types.UserImage("look", [test_image()])],
      session_info.Idle,
    )
  let assert Ok(_) =
    store.write(ledger, "UPDATE images SET data=?", [sqlight.text(png)])
  let assert Error(_) = image_store.run(ledger, path <> "/backup.sqlite")
  count(ledger, "SELECT count(*) FROM images WHERE typeof(data)='text'")
  |> should.equal(1)
  cleanup(path)
}

pub fn fingerprints_ignore_where_a_payload_lives_test() -> Nil {
  let #(path, ledger) = ledger()
  let assert Ok(_) = conversation.create(ledger, session("s"))
  let assert Ok(_) =
    conversation.commit(
      ledger,
      "s",
      [types.UserImage("look", [test_image()])],
      session_info.Idle,
    )
  let stored = loaded(ledger, "s")
  let inline = [types.UserImage("look", [test_image()])]

  fingerprint(#("source", stored))
  |> should.equal(fingerprint(#("source", inline)))
  image_codec.legacy_fingerprint(#("source", stored))
  |> should.equal(Ok(old_fingerprint("source", "look", png)))
  cleanup(path)
}

pub fn thumbnails_store_by_hash_and_edge_and_release_with_parent_image_test() -> Nil {
  let #(path, ledger) = ledger()
  let assert Ok(_) = family.initialise(ledger)
  let assert Ok(_) = conversation.create(ledger, session("s"))
  let assert Ok(_) =
    conversation.commit(
      ledger,
      "s",
      [types.UserImage("look", [test_image()])],
      session_info.Idle,
    )
  let assert [types.UserImage(_, [image])] = loaded(ledger, "s")
  let assert types.StoredData(hash, _, _) = types.image_data(image)

  stored_images.thumbnail(ledger, hash, 256) |> should.equal(Ok(None))
  let thumb = <<"thumb-256":utf8>>
  stored_images.save_thumbnail(ledger, hash, 256, "image/png", thumb)
  |> should.equal(Ok(Nil))
  stored_images.thumbnail(ledger, hash, 256)
  |> should.equal(Ok(Some(#("image/png", thumb))))
  stored_images.thumbnail(ledger, hash, 512) |> should.equal(Ok(None))

  let assert Ok(snap) = conversation.capture(ledger, "s")
  let assert Ok(claim) =
    family.claim_deletion(
      ledger,
      family.DeletionRequest(
        "s",
        snap.configuration.revision,
        snap.family.revision,
        False,
      ),
      "delete-s",
      albedo_clock.monotonic_ms() + 5000,
    )
  let assert Ok(_) = conversation.delete_claimed(ledger, "s", claim, [])
  count(ledger, "SELECT count(*) FROM images") |> should.equal(0)
  count(ledger, "SELECT count(*) FROM image_thumbnails") |> should.equal(0)
  cleanup(path)
}
