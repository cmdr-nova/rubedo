//// Package-internal Erlang term upcast for `albedo_process`.

import albedo_bytes/term as bytes_term
import gleam/dynamic.{type Dynamic}

/// Box a Gleam value as `Dynamic` for Erlang interop.
pub fn to_dynamic(value: a) -> Dynamic {
  bytes_term.to_dynamic(value)
}
