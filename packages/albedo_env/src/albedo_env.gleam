//// Environment variables. `lookup` distinguishes an unset variable from an
//// empty one, and `get` reads both as `""`. `set` and `unset` change the
//// VM's environment, which every process and later child program shares.

import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/charlist.{type Charlist}
import gleam/list
import gleam/option.{type Option, None, Some}

/// The host operating system reported by Erlang's `os:type/0`, separating the
/// OS family (`unix` or `win32`) from the OS name (`linux`, `darwin`, ...).
pub type OsFamily {
  Unix(name: String)
  Win32(name: String)
}

/// The value of environment variable `name`, or `None` when it is unset.
/// A variable set to the empty string is `Some("")`.
pub fn lookup(name: String) -> Option(String) {
  let value = getenv(charlist.from_string(name))
  case decode.run(value, decode.bool) {
    Ok(False) -> None
    _ -> Some(characters_to_binary(value))
  }
}

/// The value of environment variable `name`, or `""` when it is unset.
pub fn get(name: String) -> String {
  option.unwrap(lookup(name), "")
}

/// Set environment variable `name` to `value`.
pub fn set(name: String, value: String) -> Nil {
  let _updated = putenv(charlist.from_string(name), charlist.from_string(value))
  Nil
}

/// Remove environment variable `name`. An unset variable stays unset.
pub fn unset(name: String) -> Nil {
  let _removed = unsetenv(charlist.from_string(name))
  Nil
}

/// Every environment variable currently set in the VM, as `#(name, value)`.
pub fn all() -> List(#(String, String)) {
  list.map(os_env(), fn(entry) {
    #(charlist.to_string(entry.0), charlist.to_string(entry.1))
  })
}

/// Every environment variable currently set in the VM, as raw Erlang charlists.
pub fn raw_env() -> List(#(Charlist, Charlist)) {
  os_env()
}

/// The OS process identifier of the running BEAM VM, as decimal text.
pub fn os_pid() -> String {
  charlist.to_string(erlang_os_getpid())
}

/// The host operating system family and name reported by `os:type/0`.
pub fn os_type() -> OsFamily {
  let #(family, name) = erlang_os_type()
  let os_name = atom.to_string(name)
  case atom.to_string(family) {
    "win32" -> Win32(os_name)
    _ -> Unix(os_name)
  }
}

@external(erlang, "os", "env")
fn os_env() -> List(#(Charlist, Charlist))

@external(erlang, "os", "getpid")
fn erlang_os_getpid() -> Charlist

@external(erlang, "os", "type")
fn erlang_os_type() -> #(Atom, Atom)

@external(erlang, "os", "putenv")
fn putenv(name: Charlist, value: Charlist) -> Bool

@external(erlang, "os", "unsetenv")
fn unsetenv(name: Charlist) -> Bool

@external(erlang, "os", "getenv")
fn getenv(name: Charlist) -> Dynamic

@external(erlang, "unicode", "characters_to_binary")
fn characters_to_binary(characters: Dynamic) -> String
