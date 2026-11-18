//// Role aliases change the OS process name of a Python child without
//// changing Python's arguments. The alias lives in the virtual environment's
//// bin directory, or in `$ALBEDO_HOME/bin` for other interpreters.

import albedo_sdk/settings
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom.{type Atom}
import gleam/int

/// The interpreter of a macOS framework build, relative to its prefix.
const framework_app = "Resources/Python.app/Contents/MacOS/Python"

/// How many symbolic links `interpreter` follows to find a framework.
const link_hops = 40

/// A named executable for `python` in `role`, or the interpreter path when
/// naming is unavailable.
pub fn python(python: String, role: String) -> String {
  let venv = in_venv(python)
  let python = interpreter(python, venv)
  let name = case role, darwin() {
    "spare", True -> "albedo-kernel"
    _, _ -> "albedo-" <> role
  }
  // CPython looks for pyvenv.cfg beside the invoked executable or its
  // parent. An alias outside the venv would silently lose its dependencies.
  let bin = case venv {
    True -> dirname(python)
    False -> join(settings.home(), "bin")
  }
  let path = absname(join(bin, name))
  case read_link(path) {
    Ok(link) if link == python -> path
    Ok(link) if venv ->
      case
        target(absname_from(link, bin), link_hops) == target(python, link_hops)
      {
        True -> path
        False -> refresh(python, path)
      }
    _ -> refresh(python, path)
  }
}

/// A macOS framework's bin/python is a stub that re-execs Python.app's
/// executable, which then shows as "Python". The alias points at that one
/// instead. A venv keeps its stub, which tells the interpreter where it is.
fn interpreter(python: String, venv: Bool) -> String {
  let app = join(dirname(dirname(target(python, link_hops))), framework_app)
  case darwin() && !venv && is_regular(app) {
    True -> app
    False -> python
  }
}

fn in_venv(python: String) -> Bool {
  let bin = dirname(python)
  is_regular(join(bin, "pyvenv.cfg"))
  || is_regular(join(dirname(bin), "pyvenv.cfg"))
}

fn target(path: String, hops: Int) -> String {
  case hops, read_link(path) {
    0, _ -> path
    _, Ok(link) -> target(absname_from(link, dirname(path)), hops - 1)
    _, Error(Nil) -> path
  }
}

/// Replaces the alias through a temporary link renamed over it. Any failure
/// answers the interpreter itself.
fn refresh(python: String, path: String) -> String {
  let temporary =
    path
    <> "."
    <> characters_to_binary(os_getpid())
    <> "."
    <> int.to_string(unique_integer([atom.create("positive")]))
  let ok = atom.to_dynamic(atom.create("ok"))
  let answer = case
    ensure_dir(path) == ok
    && make_symlink(python, temporary) == ok
    && rename(temporary, path) == ok
  {
    True -> path
    False -> python
  }
  let _ = delete(temporary)
  answer
}

fn darwin() -> Bool {
  os_type() == #(atom.create("unix"), atom.create("darwin"))
}

fn read_link(path: String) -> Result(String, Nil) {
  case file_read_link(path) {
    Ok(target) -> Ok(characters_to_binary(target))
    Error(_) -> Error(Nil)
  }
}

@external(erlang, "file", "read_link")
fn file_read_link(path: String) -> Result(Dynamic, Dynamic)

@external(erlang, "filename", "join")
fn join(directory: String, name: String) -> String

@external(erlang, "filename", "dirname")
fn dirname(path: String) -> String

@external(erlang, "filename", "absname")
fn absname(path: String) -> String

@external(erlang, "filename", "absname")
fn absname_from(path: String, directory: String) -> String

@external(erlang, "filelib", "is_regular")
fn is_regular(path: String) -> Bool

@external(erlang, "filelib", "ensure_dir")
fn ensure_dir(path: String) -> Dynamic

@external(erlang, "file", "make_symlink")
fn make_symlink(existing: String, new: String) -> Dynamic

@external(erlang, "file", "rename")
fn rename(source: String, destination: String) -> Dynamic

@external(erlang, "file", "delete")
fn delete(path: String) -> Dynamic

@external(erlang, "os", "type")
fn os_type() -> #(Atom, Atom)

@external(erlang, "os", "getpid")
fn os_getpid() -> Dynamic

@external(erlang, "unicode", "characters_to_binary")
fn characters_to_binary(characters: Dynamic) -> String

@external(erlang, "erlang", "unique_integer")
fn unique_integer(options: List(Atom)) -> Int
