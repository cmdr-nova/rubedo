//// Native-value operations for persisted Erlang indexes and JSON interop.
//// Keep these at the foreign-data boundary; use typed comparators for new data.

import gleam/dynamic.{type Dynamic}

/// Erlang term ordering, including nested tuples and foreign scalar values.
@external(erlang, "lists", "sort")
pub fn sort(values: List(a)) -> List(a)

/// Erlang term ordering with duplicates removed, preserving legacy index order.
@external(erlang, "lists", "usort")
pub fn unique_sorted(values: List(a)) -> List(a)

/// The JSON decoder's null term. This is distinct from Gleam's Nil on Erlang.
pub fn json_null() -> Dynamic {
  to_dynamic(Null)
}

/// Box a Gleam value as `Dynamic` for Erlang interop.
@external(erlang, "gleam_stdlib", "identity")
pub fn to_dynamic(value: a) -> Dynamic

// Compiles to the atom `null`, which OTP's `json` module reads and writes.
type JsonNull {
  Null
}
