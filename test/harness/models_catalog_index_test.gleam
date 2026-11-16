//// The saved catalog index is read instead of the catalog when its revision
//// matches. Each catalog here is unparsable, so an answer proves the index
//// was read. Version 3 indexes, written by the Erlang cache before version
//// 4, must keep loading after an upgrade.

import albedo/harness/extensions/models/catalog
import albedo/harness/extensions/models/catalog_cache
import albedo_file/revision as file_revision
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/int
import gleam/json
import gleam/string
import gleeunit/should

const source =
  "{\"p\":{\"api\":\"https://p.example/v1\",\"models\":{\"m\":{\"id\":\"m\",\"limit\":{\"context\":8000,\"output\":1000},\"modalities\":{\"input\":[\"text\"]}}}}}"

pub fn index_versions_load_without_parsing_test() -> Nil {
  let directory = "/tmp/albedo-models-index-" <> int.to_string(unique())
  let assert Ok(raw) = json.parse(source, decode.dynamic)
  let assert Ok(prepared) = catalog.prepare(raw)
  let expected = #(prepared.index, prepared.providers)

  // A parse writes the current index beside a valid catalog.
  let parsed = directory <> "/parsed.json"
  write(parsed, <<source:utf8>>)
  catalog_cache.catalog(parsed) |> should.equal(Ok(expected))
  let assert Ok(current) = read(parsed <> ".index")

  // An unparsable catalog of the same revision answers from that index.
  let copied = directory <> "/copied.json"
  unparsable_twin(parsed, copied)
  write(copied <> ".index", current)
  catalog_cache.catalog(copied) |> should.equal(Ok(expected))

  // The same for an index in the version 3 map shape.
  let legacy = directory <> "/legacy.json"
  unparsable_twin(parsed, legacy)
  let assert Ok(file_revision.Regular(revision)) = file_revision.read(legacy)
  let saved =
    dict.from_list([
      #(atom.create("index"), coerce(prepared.index)),
      #(atom.create("providers"), coerce(prepared.providers)),
    ])
  write(
    legacy <> ".index",
    term_to_binary(#(3, #(revision.size, revision.modified), saved), [
      Compressed(1),
    ]),
  )
  catalog_cache.catalog(legacy) |> should.equal(Ok(expected))

  // An index of another revision is ignored.
  let stale = directory <> "/stale.json"
  write(stale, <<string.repeat(" ", string.length(source) + 1):utf8>>)
  write(stale <> ".index", current)
  catalog_cache.catalog(stale)
  |> should.equal(Error("models catalog is not valid JSON"))
  let _ = del_dir_r(directory)
  Nil
}

/// `to` gets the same size and modification time as `from`, but bytes no
/// JSON parser accepts.
fn unparsable_twin(from: String, to: String) -> Nil {
  let assert Ok(file_revision.Regular(revision)) = file_revision.read(from)
  write(to, <<string.repeat("x", revision.size):utf8>>)
  let assert Ok(Nil) = file_revision.set_modified(to, revision.modified)
  Nil
}

fn write(path: String, bytes: BitArray) -> Nil {
  let _ = ensure_dir(path)
  let assert True =
    write_file(path, bytes) == atom.to_dynamic(atom.create("ok"))
  Nil
}

type Option {
  Compressed(Int)
}

@external(erlang, "erlang", "term_to_binary")
fn term_to_binary(value: a, options: List(Option)) -> BitArray

@external(erlang, "file", "read_file")
fn read(path: String) -> Result(BitArray, Dynamic)

@external(erlang, "file", "write_file")
fn write_file(path: String, bytes: BitArray) -> Dynamic

@external(erlang, "filelib", "ensure_dir")
fn ensure_dir(path: String) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic

@external(erlang, "erlang", "unique_integer")
fn unique() -> Int

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> Dynamic
