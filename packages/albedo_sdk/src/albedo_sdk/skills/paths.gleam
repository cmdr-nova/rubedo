//// Path resolution, relative-path validation, and per-walk link memoization
//// for Agent Skills on disk.

import albedo_file
import albedo_file/info as file_info
import albedo_process/local
import gleam/bool
import gleam/dict.{type Dict}
import gleam/erlang/atom.{type Atom}
import gleam/list
import gleam/option.{None, Some}
import gleam/string

/// Lookups past this many symbolic links fail with `eloop`.
const max_link_hops = 40

/// Whether `relative` is a safe relative path without parent traversal or NUL.
@internal
pub fn valid_relative(relative: String) -> Bool {
  relative != ""
  && !albedo_file.is_absolute(relative)
  && !string.contains(relative, "\u{0}")
  && list.all(albedo_file.split(relative), fn(part) {
    part != "" && part != "." && part != ".."
  })
}

/// `path` made absolute with every symbolic link resolved, one component at
/// a time.
@internal
pub fn realpath(path: String) -> Result(String, Atom) {
  resolve_path(albedo_file.absolute(path), 0)
}

fn resolve_path(path: String, hops: Int) -> Result(String, Atom) {
  use <- bool.lazy_guard(when: hops > max_link_hops, return: fn() {
    Error(atom.create("eloop"))
  })
  case albedo_file.split(albedo_file.absolute(path)) {
    [root, ..parts] -> resolve_parts(root, parts, hops)
    [] -> Error(atom.create("enoent"))
  }
}

fn resolve_parts(
  current: String,
  parts: List(String),
  hops: Int,
) -> Result(String, Atom) {
  case parts {
    [] ->
      case link_info(current) {
        Ok(file_info.Info(kind: file_info.Symlink, ..)) ->
          resolve_link(current, [], hops)
        Ok(_) -> Ok(albedo_file.absolute(current))
        Error(reason) -> Error(file_info.reason(reason))
      }
    [".", ..rest] -> resolve_parts(current, rest, hops)
    ["..", ..rest] -> resolve_parts(albedo_file.dirname(current), rest, hops)
    [part, ..rest] -> {
      let next = albedo_file.join_all([current, part])
      case link_info(next) {
        Ok(file_info.Info(kind: file_info.Symlink, ..)) ->
          resolve_link(next, rest, hops)
        Ok(_) -> resolve_parts(next, rest, hops)
        Error(reason) -> Error(file_info.reason(reason))
      }
    }
  }
}

fn resolve_link(
  link: String,
  rest: List(String),
  hops: Int,
) -> Result(String, Atom) {
  case albedo_file.read_link(link) {
    Ok(target) -> {
      let base = case albedo_file.is_absolute(target) {
        True -> target
        False -> albedo_file.join_all([albedo_file.dirname(link), target])
      }
      resolve_path(albedo_file.join_all([base, ..rest]), hops + 1)
    }
    Error(err) -> Error(file_info.reason(err))
  }
}

// ---------------------------------------------------------------------------
// Link lookups shared within one walk

/// While a walk runs, every path component's link lookup is kept in the
/// process dictionary, so one walk looks each shared prefix up once. On a
/// machine starved of CPU every lookup is a wait, so the same facts are read
/// in far fewer of them. Threading the memo through every resolution would
/// change every signature here for a cache that lives for one call.
@internal
pub fn with_link_memo(run: fn() -> a) -> a {
  let key = memo_key()
  case local.get(key) {
    Some(_) -> run()
    None -> local.with_value(key, dict.new(), run)
  }
}

fn memo_key() -> local.Key(
  Nil,
  Dict(String, Result(file_info.Info, file_info.Error)),
) {
  local.key("albedo_sdk/skills/paths", Nil)
}

@internal
pub fn link_info(path: String) -> Result(file_info.Info, file_info.Error) {
  let key = memo_key()
  case local.get(key) {
    None -> file_info.read_link(path)
    Some(memo) ->
      case dict.get(memo, path) {
        Ok(known) -> known
        Error(Nil) -> {
          let fresh = file_info.read_link(path)
          local.put(key, dict.insert(memo, path, fresh))
          fresh
        }
      }
  }
}
