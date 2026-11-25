//// Inserts owner-supplied SQL fragments into a generated template.
//// Bind values through SQLite. Quote schema identifiers before inserting them.

import gleam/list
import gleam/string
import sqlight

/// The SQL is a generated fragment. Its values remain SQLite bind arguments.
pub type Predicate =
  #(String, List(sqlight.Value))

pub fn predicates(
  before: String,
  after: String,
  predicates: List(Predicate),
) -> String {
  before
  <> string.concat(list.map(predicates, fn(part) { " " <> part.0 }))
  <> after
}

pub fn bindings(
  predicates: List(Predicate),
  then remaining: List(sqlight.Value),
) -> List(sqlight.Value) {
  list.flat_map(predicates, fn(part) { part.1 }) |> list.append(remaining)
}
