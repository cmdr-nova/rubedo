//// Package-internal Erlang term upcast for `albedo_process`, which does not
//// depend on `albedo_bytes`.

import gleam/dynamic.{type Dynamic}

/// Box a Gleam value as `Dynamic` for Erlang interop.
@external(erlang, "gleam_stdlib", "identity")
pub fn to_dynamic(value: a) -> Dynamic
