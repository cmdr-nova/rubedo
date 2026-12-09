//// Typed entries in the calling process's dictionary. Each owner uses a
//// unique namespace and stores one value type under each key. A spawned
//// process starts with an empty dictionary.

import albedo_protect
import gleam/option.{type Option, None, Some}

pub opaque type Key(name, value) {
  Key(namespace: String, name: name)
}

pub fn key(namespace: String, name: name) -> Key(name, value) {
  Key(namespace, name)
}

// An absent dictionary key reads as the atom `undefined`. Wrapping every
// stored value distinguishes absence even when the value itself is that atom.
type Entry(value) {
  Undefined
  Stored(value)
}

pub fn get(key: Key(name, value)) -> Option(value) {
  case read(key) {
    Undefined -> None
    Stored(value) -> Some(value)
  }
}

pub fn put(key: Key(name, value), value: value) -> Nil {
  let _previous = write(key, Stored(value))
  Nil
}

pub fn take(key: Key(name, value)) -> Option(value) {
  case erase(key) {
    Undefined -> None
    Stored(value) -> Some(value)
  }
}

/// Restore the previous entry after `run` returns or raises.
pub fn with_value(key: Key(name, value), value: value, run: fn() -> a) -> a {
  let previous = write(key, Stored(value))
  albedo_protect.finally(run, fn() {
    case previous {
      Undefined -> {
        let _erased = erase(key)
        Nil
      }
      Stored(value) -> put(key, value)
    }
  })
}

@external(erlang, "erlang", "get")
fn read(key: Key(name, value)) -> Entry(value)

@external(erlang, "erlang", "put")
fn write(key: Key(name, value), value: Entry(value)) -> Entry(value)

@external(erlang, "erlang", "erase")
fn erase(key: Key(name, value)) -> Entry(value)
