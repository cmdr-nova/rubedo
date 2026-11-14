//// What a path names, without following a final symbolic link, for checks
//// that a secret file is a private regular file before reading it.

import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/result

pub type Kind {
  Regular
  Directory
  Symlink
  Device
  Other
}

pub type Status {
  Status(kind: Kind, size: Int, mode: Int)
}

pub type StatusError {
  /// Nothing exists at the path.
  Missing
  /// The path could not be inspected, for example for want of permission.
  Unreadable
}

/// The kind, size in bytes, and permission bits of `path` itself. A symbolic
/// link reports `Symlink`, not what it points to.
pub fn link_status(path: String) -> Result(Status, StatusError) {
  case read_link_info(path) {
    Ok(info) -> decode.run(info, decoder()) |> result.replace_error(Unreadable)
    Error(reason) ->
      case atom.to_dynamic(atom.create("enoent")) == reason {
        True -> Error(Missing)
        False -> Error(Unreadable)
      }
  }
}

/// `name` joined to `directory` as one path.
@external(erlang, "filename", "join")
pub fn join(directory: String, name: String) -> String

/// Fields 1, 2, and 7 of OTP's `#file_info{}` record: size, type, and mode.
fn decoder() -> decode.Decoder(Status) {
  use size <- decode.field(1, decode.int)
  use kind <- decode.field(2, atom.decoder())
  use mode <- decode.field(7, decode.int)
  decode.success(Status(
    case atom.to_string(kind) {
      "regular" -> Regular
      "directory" -> Directory
      "symlink" -> Symlink
      "device" -> Device
      _ -> Other
    },
    size,
    mode,
  ))
}

@external(erlang, "file", "read_link_info")
fn read_link_info(path: String) -> Result(Dynamic, Dynamic)
