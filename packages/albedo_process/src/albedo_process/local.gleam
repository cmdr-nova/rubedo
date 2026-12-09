//// Typed entries in the calling process's dictionary. Each owner uses a
//// unique namespace and stores one value type under each key. A spawned
//// process starts with an empty dictionary.

import albedo_protect
import gleam/erlang/process.{type Pid}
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

/// Reads `key` from `pid`'s process dictionary without messaging it. Returns
/// `None` when `pid` has exited or has no entry for `key`.
pub fn peek(pid: Pid, key: Key(name, value)) -> Option(value) {
  let info = process_info(pid, Dictionary(key))
  case is_tuple(info) {
    False -> None
    True ->
      case second(2, info) {
        Undefined -> None
        Stored(value) -> Some(value)
      }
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

type ProcessInfoItem(name, value) {
  Dictionary(Key(name, value))
}

type DictionaryItem(name, value)

@external(erlang, "erlang", "get")
fn read(key: Key(name, value)) -> Entry(value)

@external(erlang, "erlang", "put")
fn write(key: Key(name, value), value: Entry(value)) -> Entry(value)

@external(erlang, "erlang", "erase")
fn erase(key: Key(name, value)) -> Entry(value)

@external(erlang, "erlang", "process_info")
fn process_info(
  pid: Pid,
  item: ProcessInfoItem(name, value),
) -> DictionaryItem(name, value)

@external(erlang, "erlang", "is_tuple")
fn is_tuple(value: DictionaryItem(name, value)) -> Bool

@external(erlang, "erlang", "element")
fn second(index: Int, tuple: DictionaryItem(name, value)) -> Entry(value)
