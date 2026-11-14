//// A table merged by id from layer files, such as a shipped default, a
//// remote copy, and a local override. The cache-ttl and context-limits
//// tables share it.
////
//// Each layer file is parsed once per revision (size and mtime). A malformed
//// file keeps that layer's last good entries. The typed table is rebuilt
//// only when a layer's revision or report changes. Both caches live in
//// persistent terms, so a lookup costs one stat per layer.

import albedo/harness/file_info
import albedo/harness/sdk/credential_store
import albedo/harness/sdk/protect
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// Layer files above this size are not read.
const max_bytes = 1_048_576

/// One layer: its name and its file, if it has one.
pub type Layer {
  Layer(name: String, path: Option(String))
}

/// A layer as the table reports it.
pub type Report {
  Report(name: String, path: String, loaded: Bool, error: Option(String))
}

pub type Source(table) {
  Source(
    /// Separates this table's cached parses from every other table's.
    owner: String,
    /// Names the table in every error, such as `cache-ttl`.
    label: String,
    /// The layers in precedence order, later ones winning.
    layers: List(Layer),
    /// A parsed file's entries, checked enough to merge by id.
    validate: fn(Dynamic) -> Result(List(Dict(String, Dynamic)), String),
    /// The typed table from each layer's entries, in precedence order, and
    /// the layer reports.
    build: fn(List(#(String, Entries)), List(Report)) -> table,
  )
}

pub type Entries =
  List(Dict(String, Dynamic))

/// A layer file's size and POSIX mtime.
type Revision =
  #(Int, Int)

type Resolved {
  Resolved(
    name: String,
    path: Option(String),
    revision: Option(Revision),
    loaded: Bool,
    error: Option(String),
    entries: Entries,
  )
}

/// What decides whether a cached merged table is still current.
type Key =
  #(String, Option(String), Option(Revision), Bool, Option(String))

/// A file's parse at one revision, and the last good entries before it.
type Parsed {
  Parsed(revision: Revision, outcome: Result(Entries, String), last: Entries)
}

type CacheKey {
  MergedTable(owner: String)
  ParsedLayer(owner: String, path: String)
}

/// The merged table, rebuilt only when a layer changed.
pub fn table(source: Source(table)) -> Result(table, String) {
  protect.attempt(fn() {
    let resolved = list.map(source.layers, resolve(source, _))
    let key = list.map(resolved, key)
    case get(MergedTable(source.owner), None) {
      Some(#(cached, table)) if cached == key -> table
      _ -> {
        let table =
          source.build(
            list.map(resolved, fn(layer) { #(layer.name, layer.entries) }),
            list.map(resolved, report),
          )
        let _ = put(MergedTable(source.owner), Some(#(key, table)))
        table
      }
    }
  })
  |> result.replace_error(source.label <> " table could not be read")
}

/// Drops what is cached for a layer file that was just replaced: a new file
/// can have the same size and mtime as the one before it.
pub fn forget(owner: String, path: String) -> Nil {
  let _ = erase(ParsedLayer(owner, path))
  let _ = erase(MergedTable(owner))
  Nil
}

fn resolve(source: Source(table), layer: Layer) -> Resolved {
  let label = source.label
  case layer.path {
    None ->
      Resolved(
        layer.name,
        None,
        None,
        False,
        Some("no shipped " <> label <> " table"),
        [],
      )
    Some(path) -> {
      let unread = fn(error) {
        Resolved(
          layer.name,
          Some(path),
          None,
          False,
          Some(error),
          last(source, path),
        )
      }
      case file_info.read(path) {
        Ok(file_info.Info(kind: file_info.Regular, size:, mtime:, ..))
          if size <= max_bytes
        -> {
          let revision = #(size, mtime)
          case get(ParsedLayer(source.owner, path), None) {
            Some(Parsed(cached, Ok(entries), _)) if cached == revision ->
              Resolved(
                layer.name,
                Some(path),
                Some(revision),
                True,
                None,
                entries,
              )
            Some(Parsed(cached, Error(reason), last)) if cached == revision ->
              Resolved(
                layer.name,
                Some(path),
                Some(revision),
                False,
                Some(reason),
                last,
              )
            _ -> parse(source, layer.name, path, revision)
          }
        }
        Ok(file_info.Info(kind: file_info.Regular, ..)) ->
          unread(label <> " table exceeds 1 MiB")
        Ok(_) -> unread(label <> " table is not a regular file")
        Error(reason) ->
          case file_info.is(reason, "enoent") {
            True -> {
              let error = case layer.name {
                "default" -> Some("no shipped " <> label <> " table")
                _ -> None
              }
              Resolved(layer.name, Some(path), None, False, error, [])
            }
            False -> unread(label <> " table could not be read")
          }
      }
    }
  }
}

/// A stable parse or shape failure is remembered for its revision. A read
/// failure keeps the last good entries but is retried on the next read, even
/// at that revision.
fn parse(
  source: Source(table),
  name: String,
  path: String,
  revision: Revision,
) -> Resolved {
  case credential_store.read_json(path) {
    Ok(raw) -> save(source, name, path, revision, source.validate(raw))
    Error(reason) ->
      case reason == atom.create("invalid") {
        True ->
          save(
            source,
            name,
            path,
            revision,
            Error(source.label <> " table is not valid JSON"),
          )
        False ->
          Resolved(
            name,
            Some(path),
            Some(revision),
            False,
            Some(source.label <> " table could not be read"),
            last(source, path),
          )
      }
  }
}

fn save(
  source: Source(table),
  name: String,
  path: String,
  revision: Revision,
  outcome: Result(Entries, String),
) -> Resolved {
  case outcome {
    Ok(entries) -> {
      let _ =
        put(
          ParsedLayer(source.owner, path),
          Some(Parsed(revision, outcome, entries)),
        )
      Resolved(name, Some(path), Some(revision), True, None, entries)
    }
    Error(reason) -> {
      let last = last(source, path)
      let _ =
        put(
          ParsedLayer(source.owner, path),
          Some(Parsed(revision, outcome, last)),
        )
      Resolved(name, Some(path), Some(revision), False, Some(reason), last)
    }
  }
}

/// The entries of the last good parse of `path`, if any.
fn last(source: Source(table), path: String) -> Entries {
  case get(ParsedLayer(source.owner, path), None) {
    Some(Parsed(last:, ..)) -> last
    None -> []
  }
}

fn key(layer: Resolved) -> Key {
  #(layer.name, layer.path, layer.revision, layer.loaded, layer.error)
}

fn report(layer: Resolved) -> Report {
  Report(layer.name, option.unwrap(layer.path, ""), layer.loaded, layer.error)
}

@external(erlang, "persistent_term", "get")
fn get(key: CacheKey, default: Option(a)) -> Option(a)

@external(erlang, "persistent_term", "put")
fn put(key: CacheKey, value: Option(a)) -> Dynamic

@external(erlang, "persistent_term", "erase")
fn erase(key: CacheKey) -> Bool

/// An entry map is already a dynamic value, which the table decoders read.
@external(erlang, "gleam_stdlib", "identity")
pub fn entry_value(entry: Dict(String, Dynamic)) -> Dynamic
