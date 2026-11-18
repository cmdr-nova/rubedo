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
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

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
  let _ = del_dir_r(next)
  let replaced = {
    use _ <- result.try(file_result(ensure_path(next)))
    use _ <- result.try(
      list.filter(files, fn(entry) { safe(entry.0) })
      |> list.try_each(fn(entry) {
        let path = albedo_file.join(next, entry.0)
        use _ <- result.try(file_result(ensure_dir(path)))
        file_result(write_file(path, entry.1))
      }),
    )
    use _ <- result.try(file_result(write_file(stamp(next), <<>>)))
    let _ = del_dir_r(mirror)
    file_result(rename(next, mirror))
  }
  case replaced {
    Ok(Nil) -> Ok(Nil)
    Error(reason) -> {
      let _ = del_dir_r(next)
      Error("mirroring project files failed: " <> reason)
    }
  }
}

fn safe(relative: String) -> Bool {
  relative != ""
  && pathtype(relative) == atom.create("relative")
  && !list.contains(split(relative), "..")
}

/// OTP's `ok`, or the reason of its `{error, Reason}` as text.
fn file_result(answer: Dynamic) -> Result(Nil, String) {
  case answer == atom.to_dynamic(atom.create("ok")) {
    True -> Ok(Nil)
    False -> {
      let reason = element(2, answer)
      case decode.run(reason, atom.decoder()) {
        Ok(name) -> Error(atom.to_string(name))
        Error(_) -> Error(string.inspect(reason))
      }
    }
  }
}

@external(erlang, "erlang", "element")
fn element(index: Int, tuple: Dynamic) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic

@external(erlang, "filelib", "ensure_path")
fn ensure_path(path: String) -> Dynamic

@external(erlang, "filelib", "ensure_dir")
fn ensure_dir(path: String) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file(path: String, data: BitArray) -> Dynamic

@external(erlang, "file", "rename")
fn rename(from: String, to: String) -> Dynamic

@external(erlang, "filename", "pathtype")
fn pathtype(path: String) -> atom.Atom

@external(erlang, "filename", "split")
fn split(path: String) -> List(String)
