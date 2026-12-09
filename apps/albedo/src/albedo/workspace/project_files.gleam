//// Project files the daemon itself reads from a workspace (AGENTS.md and the
//// other instruction files, project skills). A local workspace is read in
//// place. A remote one is gathered from its host in one ssh round trip into
//// a daemon-side mirror under `$ALBEDO_HOME/mirror/`, which the same readers
//// then read as if it were the workspace. A mirror is refreshed at most
//// every few seconds, so composing one session reads the host once.

import albedo/workspace/ssh
import albedo_bytes/digest
import albedo_bytes/scalars
import albedo_clock
import albedo_file
import albedo_file/info as file_info
import albedo_sdk/location
import albedo_sdk/settings
import gleam/bit_array
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// Observe an existing mirror without contacting its host or refreshing files.
/// A missing mirror leaves only the daemon's home sources for inspection.
pub fn observed(workspace: String) -> Option(String) {
  case location.parse(workspace) {
    Ok(location.Remote(..)) -> {
      let mirror = settings.home() <> "/mirror/" <> mirror_name(workspace)
      case mirrored(mirror) {
        True -> Some(mirror)
        False -> None
      }
    }
    _ -> Some(workspace)
  }
}

fn mirrored(mirror: String) -> Bool {
  albedo_file.is_regular(stamp(mirror))
}

/// The directory to read `workspace`'s project files from, or why there is
/// none right now (a host out of reach), which the readers report as a
/// warning while the home directories still count.
/// Use the running kernel's installed bundle when recorded, so preparation
/// can read project inputs without provisioning another environment.
pub fn readable(
  workspace: String,
  run_dir: Option(String),
) -> Result(String, String) {
  case location.parse(workspace) {
    Ok(location.Remote(path:, ..) as at) -> {
      use target <- result.try(
        location.ssh_target(at) |> result.replace_error("not a remote host"),
      )
      let mirror = settings.home() <> "/mirror/" <> mirror_name(workspace)
      case fresh(mirror, fresh_ms) {
        True -> Ok(mirror)
        False -> refresh(target, path, mirror, run_dir)
      }
    }
    _ -> Ok(workspace)
  }
}

const fresh_ms = 5000

fn refresh(
  target: String,
  path: String,
  mirror: String,
  run_dir: Option(String),
) -> Result(String, String) {
  let request =
    json.object([
      #("route", json.string("project")),
      #("dir", json.string(path)),
    ])
  use answer <- result.try(ssh.gather_project(target, run_dir, request, 20_000))
  let decoder = {
    use directory <- decode.field("directory", decode.bool)
    use files <- decode.optional_field(
      "files",
      dict.new(),
      decode.dict(decode.string, decode.string),
    )
    decode.success(#(directory, files))
  }
  use #(directory, files) <- result.try(
    json.parse(answer, decoder)
    |> result.replace_error("the gather on " <> target <> " answered badly"),
  )
  case directory {
    False -> Error(path <> " is not a folder on " <> target)
    True -> {
      let files =
        dict.to_list(files)
        |> list.filter_map(fn(file) {
          bit_array.base64_decode(file.1)
          |> result.map(fn(data) { #(file.0, data) })
        })
      replace(mirror, files)
      |> result.replace(mirror)
    }
  }
}

/// A mirror's directory name: the first 24 hex digits of the workspace's
/// SHA-256.
fn mirror_name(workspace: String) -> String {
  bit_array.from_string(workspace)
  |> digest.sha256
  |> digest.hex
  |> scalars.take(24)
}

/// The file whose presence marks a whole mirror and whose mtime says how
/// fresh it is.
fn stamp(mirror: String) -> String {
  albedo_file.join(mirror, ".albedo-mirror")
}

fn fresh(mirror: String, within_ms: Int) -> Bool {
  case file_info.read(stamp(mirror)) {
    Ok(info) ->
      albedo_clock.system_seconds() - info.mtime < int.max(1, within_ms / 1000)
    Error(_) -> False
  }
}

/// Replaces a mirror whole: written beside it, then renamed, so a reader
/// never sees half of one. A path that would leave the mirror is skipped.
fn replace(
  mirror: String,
  files: List(#(String, BitArray)),
) -> Result(Nil, String) {
  let next = mirror <> ".next"
  let _cleared = albedo_file.delete_tree(next)
  let replaced = {
    use _ <- result.try(file_result(albedo_file.ensure_directory(next)))
    use _ <- result.try(
      list.filter(files, fn(entry) { safe(entry.0) })
      |> list.try_each(fn(entry) {
        let path = albedo_file.join(next, entry.0)
        use _ <- result.try(file_result(albedo_file.make_parent(path)))
        file_result(albedo_file.write(path, entry.1))
      }),
    )
    use _ <- result.try(file_result(albedo_file.write(stamp(next), <<>>)))
    let _removed = albedo_file.delete_tree(mirror)
    file_result(albedo_file.move(next, mirror))
  }
  case replaced {
    Ok(Nil) -> Ok(Nil)
    Error(reason) -> {
      let _cleaned = albedo_file.delete_tree(next)
      Error("mirroring project files failed: " <> reason)
    }
  }
}

fn safe(relative: String) -> Bool {
  relative != ""
  && albedo_file.is_relative(relative)
  && !list.contains(albedo_file.split(relative), "..")
}

/// The POSIX reason of a failed file write as text.
fn file_result(
  answer: Result(Nil, albedo_file.WriteError),
) -> Result(Nil, String) {
  result.map_error(answer, fn(err) { atom.to_string(err.reason) })
}
