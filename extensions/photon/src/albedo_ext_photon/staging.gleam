//// Daemon-owned private staging for outbound Photon attachments.
////
//// Kernel host RPC frames are capped at 8 MiB and helper stdio lines at
//// 16 MiB, while Photon attachments can reach 25 MiB. The Python binding
//// uploads chunks into a private 0700 directory under the daemon's home, the
//// daemon hashes and validates the complete regular file without storing
//// blobs in SQLite, passes its path to the local Photon helper, and removes
//// the staged file on every exit path.

import albedo_bytes/digest
import albedo_bytes/ids
import albedo_clock
import albedo_file
import albedo_file/info
import albedo_sdk/settings
import gleam/bit_array
import gleam/bool
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// Maximum outbound attachment size in bytes (25 MiB).
pub const max_attachment_bytes = 26_214_400

/// Maximum raw byte size of a single staging RPC chunk (4 MiB).
const max_chunk_bytes = 4_194_304

/// Maximum UTF-8 byte length of an attachment display filename.
const max_filename_bytes = 255

const max_staged_files = 32

const max_staged_bytes = 134_217_728

const stale_seconds = 900

pub type Staged {
  Staged(path: String, sha256: String, size: Int)
}

pub fn root() -> String {
  albedo_file.join(settings.home(), "photon-staging")
}

/// Validates a plain display filename: nonempty, at most 255 UTF-8 bytes,
/// not `.` or `..`, and free of path separators or control characters.
pub fn valid_filename(name: String) -> Result(String, String) {
  use <- bool.guard(
    when: string.trim(name) == "",
    return: Error("attachment needs a filename"),
  )
  use <- bool.guard(
    when: name == "." || name == "..",
    return: Error("attachment filename is invalid"),
  )
  use <- bool.guard(
    when: string.code_unit_size(name) > max_filename_bytes,
    return: Error("attachment filename exceeds 255 bytes"),
  )
  let invalid =
    string.to_utf_codepoints(name)
    |> list.any(fn(cp) {
      let code = string.utf_codepoint_to_int(cp)
      code < 32 || code == 127 || code == 47 || code == 92
    })
  use <- bool.guard(
    when: invalid,
    return: Error(
      "attachment filename must be a plain name without path separators or control characters",
    ),
  )
  Ok(name)
}

pub fn valid_upload_id(id: String) -> Bool {
  use <- bool.guard(when: string.code_unit_size(id) != 32, return: False)
  string.to_utf_codepoints(id)
  |> list.all(fn(cp) {
    let code = string.utf_codepoint_to_int(cp)
    { code >= 48 && code <= 57 } || { code >= 97 && code <= 102 }
  })
}

/// Stages one chunk at `offset` into `root`. When `upload_id` is `None`,
/// creates a new private 0600 file at offset 0 after pruning stale files;
/// when `Some(id)`, verifies the regular file's size equals `offset` and
/// appends `data`.
pub fn stage_chunk(
  root: String,
  upload_id: Option(String),
  offset: Int,
  data: BitArray,
) -> Result(String, String) {
  stage_chunk_at(root, upload_id, offset, data, albedo_clock.system_seconds())
}

@internal
pub fn stage_chunk_at(
  root: String,
  upload_id: Option(String),
  offset: Int,
  data: BitArray,
  now_seconds: Int,
) -> Result(String, String) {
  let size = bit_array.byte_size(data)
  use <- bool.guard(
    when: offset < 0,
    return: Error("attachment offset must be nonnegative"),
  )
  use <- bool.guard(
    when: size <= 0,
    return: Error("attachment chunk must be nonempty"),
  )
  use <- bool.guard(
    when: size > max_chunk_bytes,
    return: Error("attachment chunk exceeds 4 MiB limit"),
  )
  use <- bool.guard(
    when: offset + size > max_attachment_bytes,
    return: Error("attachment exceeds 25 MiB limit"),
  )
  case upload_id {
    None -> start_upload(root, offset, data, size, now_seconds)
    Some(id) -> append_upload(root, id, offset, data, size)
  }
}

fn start_upload(
  root: String,
  offset: Int,
  data: BitArray,
  size: Int,
  now_seconds: Int,
) -> Result(String, String) {
  use <- bool.guard(
    when: offset != 0,
    return: Error("initial attachment chunk must start at offset 0"),
  )
  use _ <- result.try(ensure_root(root))
  let #(files, total_bytes) = prune_and_count(root, now_seconds)
  use <- bool.guard(
    when: files >= max_staged_files || total_bytes + size > max_staged_bytes,
    return: Error("too many pending attachment uploads; try again"),
  )
  let id = ids.random_hex(16)
  let path = albedo_file.join(root, id)
  use _ <- result.try(
    albedo_file.replace(path, data, sync: False, mode: Some(0o600))
    |> result.replace_error("could not stage attachment"),
  )
  Ok(id)
}

fn append_upload(
  root: String,
  id: String,
  offset: Int,
  data: BitArray,
  size: Int,
) -> Result(String, String) {
  use <- bool.guard(
    when: !valid_upload_id(id),
    return: Error("invalid attachment upload id"),
  )
  let path = albedo_file.join(root, id)
  case info.read_link(path) {
    Ok(file) if file.kind == info.Regular -> {
      use <- bool.guard(
        when: file.size != offset,
        return: Error("attachment chunk offset does not match staged size"),
      )
      use <- bool.guard(
        when: file.size + size > max_attachment_bytes,
        return: Error("attachment exceeds 25 MiB limit"),
      )
      use _ <- result.try(
        albedo_file.append(path, data)
        |> result.replace_error("could not append attachment chunk"),
      )
      Ok(id)
    }
    Error(info.Missing) -> Error("unknown attachment upload id")
    _ -> Error("staged attachment is not a regular file")
  }
}

/// Validates and hashes the staged regular file inside `root`.
pub fn inspect(root: String, upload_id: String) -> Result(Staged, String) {
  use <- bool.guard(
    when: !valid_upload_id(upload_id),
    return: Error("invalid attachment upload id"),
  )
  let path = albedo_file.join(root, upload_id)
  use file <- result.try(case info.read_link(path) {
    Ok(file) if file.kind == info.Regular -> Ok(file)
    Error(info.Missing) -> Error("unknown attachment upload id")
    _ -> Error("staged attachment is not a regular file")
  })
  use <- bool.guard(
    when: file.size <= 0,
    return: Error("attachment must be nonempty"),
  )
  use <- bool.guard(
    when: file.size > max_attachment_bytes,
    return: Error("attachment exceeds 25 MiB limit"),
  )
  case albedo_file.read_within(root, upload_id, max_attachment_bytes) {
    Ok(bytes) -> {
      let size = bit_array.byte_size(bytes)
      use <- bool.guard(
        when: size <= 0,
        return: Error("attachment must be nonempty"),
      )
      let sha256 = digest.sha256(bytes) |> digest.hex
      Ok(Staged(path: albedo_file.join(root, upload_id), sha256:, size:))
    }
    Error(albedo_file.Missing) -> Error("unknown attachment upload id")
    Error(albedo_file.TooLarge) -> Error("attachment exceeds 25 MiB limit")
    Error(_) -> Error("staged attachment could not be read")
  }
}

/// Removes a staged file if `upload_id` is well-formed.
pub fn delete(root: String, upload_id: String) -> Nil {
  use <- bool.guard(when: !valid_upload_id(upload_id), return: Nil)
  albedo_file.delete(albedo_file.join(root, upload_id))
}

fn ensure_root(root: String) -> Result(Nil, String) {
  use _ <- result.try(
    albedo_file.ensure_directory(root)
    |> result.replace_error("could not create attachment staging directory"),
  )
  albedo_file.change_mode(root, 0o700)
  |> result.replace_error("could not secure attachment staging directory")
}

fn prune_and_count(root: String, now_seconds: Int) -> #(Int, Int) {
  case info.list(root) {
    Error(_) -> #(0, 0)
    Ok(entries) ->
      list.fold(entries, #(0, 0), fn(acc, entry) {
        prune_entry(root, entry, now_seconds, acc)
      })
  }
}

fn prune_entry(
  root: String,
  entry: String,
  now_seconds: Int,
  acc: #(Int, Int),
) -> #(Int, Int) {
  use <- bool.guard(when: !valid_upload_id(entry), return: acc)
  let path = albedo_file.join(root, entry)
  case info.read_link(path) {
    Ok(file) if file.kind == info.Regular ->
      case now_seconds - file.mtime >= stale_seconds {
        True -> {
          albedo_file.delete(path)
          acc
        }
        False -> #(acc.0 + 1, acc.1 + file.size)
      }
    _ -> acc
  }
}
