//// The session's durable namespace and accompanying files.

import albedo/kernel/native
import albedo/workspace/disk
import gleam/option.{type Option, None, Some}
import gleam/string

pub fn path(home: String, session: String) -> Option(String) {
  case
    session == ""
    || string.contains(session, "/")
    || string.contains(session, "..")
  {
    True -> None
    False -> Some(home <> "/kernels/" <> session <> ".state")
  }
}

pub fn originals(path: String) -> String {
  path <> ".originals"
}

pub fn discard_sidecars(path: String) -> Nil {
  let _ = disk.delete(path <> ".jobs.json")
  let _ = native.delete_tree(originals(path))
  Nil
}
