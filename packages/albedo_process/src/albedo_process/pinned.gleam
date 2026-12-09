//// Values pinned for the VM's lifetime under a namespace and a string key,
//// read by every process without copying. Each `put` and `erase` of a key
//// costs a global garbage collection pass, so pin a value that changes
//// rarely, such as a parse of one file revision. Use `albedo_process/memo`
//// for caches that change per request.

import gleam/dynamic.{type Dynamic}
import gleam/erlang/reference.{type Reference}

/// A namespace whose values all have type `value`.
pub opaque type Pinned(value) {
  Pinned(namespace: String)
}

/// The handle for `namespace`. Name it after the owning module, and give
/// one namespace a single value type.
pub fn new(namespace: String) -> Pinned(value) {
  Pinned(namespace)
}

/// The value pinned under `key`.
pub fn get(pinned: Pinned(value), key: String) -> Result(value, Nil) {
  // A fresh reference is the default, so no pinned value can equal it.
  let missing = reference.new()
  let found = persistent_get(#(pinned.namespace, key), missing)
  case found == coerce(missing) {
    True -> Error(Nil)
    False -> Ok(coerce(found))
  }
}

/// Pins `value` under `key`, replacing an earlier value.
pub fn put(pinned: Pinned(value), key: String, value: value) -> Nil {
  let _stored = persistent_put(#(pinned.namespace, key), value)
  Nil
}

/// Removes the value pinned under `key`, if any.
pub fn erase(pinned: Pinned(value), key: String) -> Nil {
  let _existed = persistent_erase(#(pinned.namespace, key))
  Nil
}

@external(erlang, "persistent_term", "get")
fn persistent_get(key: #(String, String), default: Reference) -> Dynamic

@external(erlang, "persistent_term", "put")
fn persistent_put(key: #(String, String), value: value) -> Dynamic

@external(erlang, "persistent_term", "erase")
fn persistent_erase(key: #(String, String)) -> Bool

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b
