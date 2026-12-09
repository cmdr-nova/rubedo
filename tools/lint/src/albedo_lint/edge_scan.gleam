//// Source inspection results used when validating lint allow-lists.

import albedo_lint/index.{type Index}
import albedo_lint/layout
import gleam/dict.{type Dict}
import gleam/list
import gleam/result
import simplifile

pub type Inspection(a) {
  Inspection(found: Dict(String, a), failures: List(#(String, String)))
}

pub fn collect(
  files: List(#(String, Result(a, String))),
  empty: a,
  merge: fn(a, a) -> a,
) -> Inspection(a) {
  let found =
    list.fold(files, dict.new(), fn(acc, item) {
      let #(name, parsed) = item
      case parsed {
        Ok(value) ->
          dict.insert(
            acc,
            name,
            merge(dict.get(acc, name) |> result.unwrap(empty), value),
          )
        Error(_) -> acc
      }
    })
  let failures =
    list.filter_map(files, fn(item) {
      case item {
        #(name, Error(path)) -> Ok(#(name, path))
        _ -> Error(Nil)
      }
    })
  Inspection(found:, failures:)
}

fn indexed_errors(
  indexed: Index,
  needed: List(String),
  unreadable: fn(String, simplifile.FileError) -> e,
) -> List(#(String, e)) {
  index.source_read_errors(indexed)
  |> list.filter_map(fn(entry) {
    let #(path, reason) = entry
    use name <- result.try(layout.module_of(path))
    case list.contains(needed, name) {
      True -> Ok(#(name, unreadable(path, reason)))
      False -> Error(Nil)
    }
  })
}

fn probe_missing(
  needed: List(String),
  found: Dict(String, a),
  failed: List(String),
  probe: fn(String) -> Result(e, Nil),
) -> List(#(String, e)) {
  needed
  |> list.filter(fn(name) {
    !dict.has_key(found, name) && !list.contains(failed, name)
  })
  |> list.filter_map(fn(name) {
    probe(name) |> result.map(fn(problem) { #(name, problem) })
  })
}

pub type ReadFailures(e) {
  ReadFailures(modules: List(String), errors: List(e))
}

pub fn read_failures(
  indexed: Index,
  needed: List(String),
  scan: Inspection(a),
  unreadable: fn(String, simplifile.FileError) -> e,
  probe: fn(String) -> Result(e, Nil),
) -> ReadFailures(e) {
  let indexed_errors = indexed_errors(indexed, needed, unreadable)
  let failed =
    list.append(
      list.map(scan.failures, fn(entry) { entry.0 }),
      list.map(indexed_errors, fn(entry) { entry.0 }),
    )
  let fallback = probe_missing(needed, scan.found, failed, probe)
  ReadFailures(
    modules: list.append(failed, list.map(fallback, fn(entry) { entry.0 })),
    errors: list.map(list.append(indexed_errors, fallback), fn(entry) {
      entry.1
    }),
  )
}
