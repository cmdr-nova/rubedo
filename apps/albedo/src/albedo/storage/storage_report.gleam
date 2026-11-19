//// Read-only storage accounting. SQL stays on the store owner; filesystem
//// inspection runs in the HTTP request process after the projection returns.

import albedo/kernel/cell_storage
import albedo/workspace/disk
import albedo_bytes/scalars
import albedo_clock
import albedo_sdk/store
import gleam/bool
import gleam/dict
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import gleam/string
import sqlight

pub type SessionBytes {
  SessionBytes(
    id: String,
    bytes: Int,
    title: String,
    workspace: String,
    created_at: Option(Int),
    activity_at: Option(Int),
  )
}

pub type Database {
  Database(
    sessions: List(SessionBytes),
    images: Int,
    free_pages: Int,
    page_size: Int,
    page_count: Int,
    image_count: Int,
  )
}

pub type FileBytes {
  FileBytes(path: String, bytes: Int)
}

pub type Filesystem {
  Filesystem(
    old_kernels: List(FileBytes),
    old_backups: List(FileBytes),
    database: Int,
    wal: Int,
    kernels: Int,
    backups: Int,
    other: Int,
    shell_output: Int,
    recent_backups: Int,
    recent_backup_count: Int,
  )
}

/// Filesystem accounting only. This never opens SQLite or follows storage
/// symlinks.
fn inspect(home: String, sessions: List(String)) -> Result(Filesystem, String) {
  use _ <- result.try(directory(home))
  let database = disk.join(home, "albedo.sqlite")
  use database_bytes <- result.try(regular_size(database))
  use wal <- result.try(regular_size(database <> "-wal"))
  use shm <- result.try(regular_size(database <> "-shm"))
  // Native mtimes have second precision. Strict comparison conservatively
  // delays eligibility by less than a second instead of marking a newer file
  // old.
  let cutoff = albedo_clock.system_seconds() - 30 * 24 * 60 * 60
  let known = set.from_list(sessions)
  use kernels <- result.try(storage_files(
    disk.join(home, "kernels"),
    Kernel,
    known,
    cutoff,
  ))
  use backups <- result.try(storage_files(
    disk.join(home, "backups"),
    Backup,
    known,
    cutoff,
  ))
  use shell_output <- result.try(shell_output(disk.join(home, "shell-output")))
  use names <- result.try(sorted_names(home))
  let excluded = [
    "kernels", "backups", "albedo.sqlite", "albedo.sqlite-wal",
    "albedo.sqlite-shm",
  ]
  use other <- result.try(
    list.try_fold(names, 0, fn(total, name) {
      case list.contains(excluded, name) {
        True -> Ok(total)
        False ->
          size_if_regular(disk.join(home, name))
          |> result.map(fn(size) { total + size })
      }
    }),
  )
  Ok(Filesystem(
    old_kernels: kernels.old,
    old_backups: backups.old,
    database: database_bytes,
    wal: wal + shm,
    kernels: kernels.total,
    backups: backups.total,
    other: other,
    shell_output: shell_output,
    recent_backups: backups.recent_bytes,
    recent_backup_count: backups.recent_count,
  ))
}

type StorageKind {
  Kernel
  Backup
}

type StorageFiles {
  StorageFiles(
    total: Int,
    old: List(FileBytes),
    recent_bytes: Int,
    recent_count: Int,
  )
}

/// The regular files in `dir`: their bytes, the eligible ones last written
/// before `cutoff`, and the bytes and count of recent eligible backups.
fn storage_files(
  dir: String,
  kind: StorageKind,
  known: set.Set(String),
  cutoff: Int,
) -> Result(StorageFiles, String) {
  use present <- result.try(directory(dir))
  use <- bool.guard(!present, Ok(StorageFiles(0, [], 0, 0)))
  use names <- result.try(sorted_names(dir))
  use files <- result.map(
    list.try_fold(names, StorageFiles(0, [], 0, 0), fn(files, name) {
      let path = disk.join(dir, name)
      use info <- result.try(entry_info(path))
      case info.kind {
        disk.Regular -> {
          let size = info.size
          let total = files.total + size
          Ok(
            case
              eligible(kind, name, known),
              info.modified_seconds < cutoff,
              kind
            {
              True, True, _ ->
                StorageFiles(..files, total:, old: [
                  FileBytes(path, size),
                  ..files.old
                ])
              True, False, Backup ->
                StorageFiles(
                  total:,
                  old: files.old,
                  recent_bytes: files.recent_bytes + size,
                  recent_count: files.recent_count + 1,
                )
              _, _, _ -> StorageFiles(..files, total:)
            },
          )
        }
        disk.Directory if kind == Kernel -> {
          use <- bool.guard(
            !string.ends_with(name, ".state.originals"),
            Ok(files),
          )
          use entries <- result.try(sorted_names(path))
          use bytes <- result.map(
            entries
            |> list.filter(string.ends_with(_, ".state"))
            |> list.try_fold(0, fn(total, entry) {
              size_if_regular(disk.join(path, entry))
              |> result.map(fn(size) { total + size })
            }),
          )
          StorageFiles(..files, total: files.total + bytes)
        }
        _ -> Ok(files)
      }
    }),
  )
  StorageFiles(..files, old: list.reverse(files.old))
}

fn eligible(kind: StorageKind, name: String, known: set.Set(String)) -> Bool {
  case kind {
    Kernel ->
      string.ends_with(name, ".state")
      && !set.contains(known, scalars.take(name, scalars.length(name) - 6))
    // Copies taken before breaking migrations (session/registry) and before
    // the image-store upgrade. A `.partial` copy is startup's to remove.
    Backup ->
      {
        string.starts_with(name, "albedo-before-breaking-")
        || string.starts_with(name, "albedo-before-image-store-")
      }
      && string.ends_with(name, ".sqlite")
  }
}

/// Shell captures, `<session>/<command>` files. A fork's capture is a second
/// name for its source's file, so each file counts once.
fn shell_output(dir: String) -> Result(Int, String) {
  use present <- result.try(directory(dir))
  use <- bool.guard(!present, Ok(0))
  use sessions <- result.try(sorted_names(dir))
  use files <- result.map(
    list.try_fold(sessions, dict.new(), fn(files, session) {
      let folder = disk.join(dir, session)
      use present <- result.try(directory(folder))
      use <- bool.guard(!present, Ok(files))
      use names <- result.try(sorted_names(folder))
      list.try_fold(names, files, fn(files, name) {
        use info <- result.map(entry_info(disk.join(folder, name)))
        case info.kind {
          disk.Regular ->
            dict.insert(files, #(info.device, info.inode), info.size)
          _ -> files
        }
      })
    }),
  )
  dict.values(files) |> int.sum
}

/// Whether a directory is at `path`. A missing one is `False`, and anything
/// else is an error.
fn directory(path: String) -> Result(Bool, String) {
  use found <- result.try(storage_info(path))
  case found {
    None -> Ok(False)
    Some(disk.LinkInfo(kind: disk.Directory, ..)) -> Ok(True)
    Some(_) -> fail(path, "expected a directory for storage")
  }
}

fn regular_size(path: String) -> Result(Int, String) {
  use found <- result.try(storage_info(path))
  case found {
    None -> Ok(0)
    Some(disk.LinkInfo(kind: disk.Regular, size:, ..)) -> Ok(size)
    Some(_) -> fail(path, "expected a regular file for storage")
  }
}

fn size_if_regular(path: String) -> Result(Int, String) {
  use info <- result.map(entry_info(path))
  case info.kind {
    disk.Regular -> info.size
    _ -> 0
  }
}

/// A listed entry, which must still exist.
fn entry_info(path: String) -> Result(disk.LinkInfo, String) {
  use found <- result.try(storage_info(path))
  case found {
    Some(info) -> Ok(info)
    None -> fail(path, "entry disappeared during storage inspection")
  }
}

/// What `path` names itself, `None` when nothing is there.
fn storage_info(path: String) -> Result(Option(disk.LinkInfo), String) {
  case disk.link_info(path) {
    Ok(info) -> Ok(Some(info))
    Error("enoent") -> Ok(None)
    Error(reason) -> fail(path, reason)
  }
}

fn sorted_names(path: String) -> Result(List(String), String) {
  case disk.names(path) {
    Ok(names) -> Ok(list.sort(names, string.compare))
    Error(reason) -> fail(path, reason)
  }
}

/// `"<reason>: <path>"`.
fn fail(path: String, reason: String) -> Result(a, String) {
  Error(reason <> ": " <> path)
}

pub type Observation {
  Observation(database: Database, files: Filesystem)
}

pub fn observe(db: store.Store, home: String) -> Result(Observation, String) {
  use database <- result.try(store.snapshot(db, projection))
  use files <- result.try(inspect(
    home,
    list.map(database.sessions, fn(session) { session.id }),
  ))
  Ok(Observation(database, files))
}

/// The database half of the report, read on `db` in one snapshot.
pub fn projection(db: sqlight.Connection) -> Result(Database, String) {
  use tables <- result.try(
    store.rows(db, "SELECT name FROM sqlite_master WHERE type='table'", [], {
      use value <- decode.field(0, decode.string)
      decode.success(value)
    }),
  )
  use _ <- result.try(
    case
      list.contains(tables, "sessions") && list.contains(tables, "transcript")
    {
      True -> Ok(Nil)
      False ->
        Error("storage report requires the sessions and transcript tables")
    },
  )
  let transcript =
    "COALESCE((SELECT SUM(octet_length(payload)) FROM transcript WHERE session=s.id),0)"
  let cells = case list.contains(tables, "cells") {
    False -> "0"
    True ->
      cell_storage.bytes_of_session(
        traces: list.contains(tables, "cell_traces"),
        session: "s.id",
      )
  }
  let fork_traces = case list.contains(tables, "transcript_traces") {
    True ->
      "COALESCE((SELECT SUM(octet_length(payload)) FROM transcript_traces WHERE session=s.id),0)"
    False -> "0"
  }
  let prompts =
    "COALESCE((SELECT SUM(octet_length(context)) FROM session_prompts WHERE session=s.id AND kind='pinned'),0)"
  use sessions <- result.try(
    store.rows(
      db,
      "SELECT s.id,"
        <> prompts
        <> "+"
        <> transcript
        <> "+"
        <> cells
        <> "+"
        <> fork_traces
        <> ",COALESCE(NULLIF(s.name,''),s.title),s.cwd,s.created_at,s.activity_at FROM sessions s ORDER BY s.id",
      [],
      {
        use id <- decode.field(0, decode.string)
        use bytes <- decode.field(1, decode.int)
        use title <- decode.field(2, decode.string)
        use workspace <- decode.field(3, decode.string)
        use created_at <- decode.field(4, decode.optional(decode.int))
        use activity_at <- decode.field(5, decode.optional(decode.int))
        decode.success(SessionBytes(
          id,
          bytes,
          title,
          workspace,
          created_at,
          activity_at,
        ))
      },
    ),
  )
  use images <- result.try(case list.contains(tables, "images") {
    True -> scalar(db, "SELECT COALESCE(SUM(octet_length(data)),0) FROM images")
    False -> Ok(0)
  })
  use free_pages <- result.try(scalar(db, "PRAGMA freelist_count"))
  use page_size <- result.try(scalar(db, "PRAGMA page_size"))
  use page_count <- result.try(scalar(db, "PRAGMA page_count"))
  use image_count <- result.try(case list.contains(tables, "images") {
    True -> scalar(db, "SELECT COUNT(*) FROM images")
    False -> Ok(0)
  })
  Ok(Database(sessions, images, free_pages, page_size, page_count, image_count))
}

fn scalar(db: sqlight.Connection, sql: String) -> Result(Int, String) {
  store.one(
    db,
    sql,
    [],
    {
      use value <- decode.field(0, decode.int)
      decode.success(value)
    },
    "missing storage accounting value",
  )
}
