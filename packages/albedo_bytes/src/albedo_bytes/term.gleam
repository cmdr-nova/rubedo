//// Native-value operations for persisted Erlang indexes and JSON interop.
//// Keep these at the foreign-data boundary; use typed comparators for new data.

import gleam/dynamic.{type Dynamic}

/// Erlang term ordering, including nested tuples and foreign scalar values.
@external(erlang, "lists", "sort")
pub fn sort(values: List(a)) -> List(a)

/// Erlang term ordering with duplicates removed, preserving legacy index order.
@external(erlang, "lists", "usort")
pub fn unique_sorted(values: List(a)) -> List(a)

/// The words `value` takes on a process heap, each shared subterm counted
/// every time it occurs, as copying it to another process takes them. Binaries
/// over 64 bytes count only their reference: their bytes are off the heap.
@external(erlang, "erts_debug", "flat_size")
pub fn heap_words(value: a) -> Int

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
