//// Legacy memory directory lookup, locking, naming, and atomic adoption into
//// hashed `memories/.v2/<slug>` directories. See `files.gleam` and README.md.

import albedo_bytes/digest
import albedo_bytes/ids
import albedo_bytes/scalars
import albedo_file
import albedo_file/info as file_info
import albedo_sdk/settings
import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// Size bounds enforced when adopting legacy memory files.
pub type AdoptLimits {
  AdoptLimits(max_file: Int, max_receipt: Int, receipt_too_large: String)
}

/// A legacy file adoption copies.
type Entry {
  /// `memory.md` or a journal day, at most `max_file`.
  Payload
  /// An `.imports` receipt, at most `max_receipt` and decodable.
  ImportReceipt
  /// A `.transfers` manifest: one SHA-256 digest.
  Manifest
}

/// Hashed directories live under `memories/.v2`. A legacy slug holds only
/// ASCII letters, digits, and `-`, so no legacy directory is `.v2` or inside
/// it, and no workspace's legacy directory is another's hashed one. No slug
/// starts with `.`, so the legacy lock keys `holding_legacy` names under
/// `.v2` are never a hashed directory's.
pub fn hashed_root(workspace: String) -> String {
  join([settings.home(), "memories", ".v2", slug(workspace)])
}

fn legacy_root(workspace: String) -> String {
  join([settings.home(), "memories", legacy_slug(workspace)])
}

/// Runs `run` on the directory reads of `workspace` use, under its workspace
/// lock: the hashed directory, or the legacy one while the hashed one is
/// missing. Workspaces whose legacy slugs collide share that legacy
/// directory, so `run` then also holds the legacy directory's lock, which
/// orders its import recovery against another workspace's adoption copy.
/// Locks are taken hashed first, then legacy, and never the other way.
///
/// A legacy directory whose `journal` or `.transfers` is a link is refused,
/// as adoption refuses it: through a link to another memory directory's
/// journal, recovery here would finish that directory's imports under this
/// directory's lock, racing its own adoption copy.
pub fn reading(
  workspace: String,
  run: fn(String) -> Result(a, String),
) -> Result(a, String) {
  let hashed = hashed_root(workspace)
  with_lock(hashed, fn() {
    case file_info.read(hashed) {
      Error(file_info.Missing) ->
        case legacy_directory(workspace) {
          Ok(Some(legacy)) ->
            holding_legacy(legacy, fn() {
              use _ <- result.try(legacy_subdirectory(legacy, "journal"))
              use _ <- result.try(legacy_subdirectory(legacy, ".transfers"))
              run(legacy)
            })
          Ok(None) -> run(hashed)
          Error(reason) -> Error(reason)
        }
      Ok(_) | Error(file_info.Unreadable(_)) -> run(hashed)
    }
  })
}

/// Runs `run` holding the lock of the legacy directory `legacy`, keyed by
/// what it is rather than how it is spelled: two slugs can name one legacy
/// directory, such as `Foo_Bar` and `foo-bar` on a case-insensitive file
/// system or a link to it, and both must wait for the same lock. The
/// directory is looked at again once the lock is held, and a directory
/// replaced while this waited is refused rather than used under another
/// directory's lock.
pub fn holding_legacy(
  legacy: String,
  run: fn() -> Result(a, String),
) -> Result(a, String) {
  holding_legacy_racing(legacy, fn() { Nil }, run)
}

/// `holding_legacy` with `before_lock` run between reading the directory's
/// identity and taking its lock, so a test can replace it in that window.
pub fn holding_legacy_racing(
  legacy: String,
  before_lock: fn() -> Nil,
  run: fn() -> Result(a, String),
) -> Result(a, String) {
  use identity <- result.try(directory_identity(legacy))
  before_lock()
  with_lock(
    join([settings.home(), "memories", ".v2", ".legacy-" <> identity]),
    fn() {
      case directory_identity(legacy) {
        Ok(current) if current == identity -> run()
        Ok(_) | Error(_) ->
          Error("legacy memory directory changed while waiting for its lock")
      }
    },
  )
}

fn directory_identity(directory: String) -> Result(String, String) {
  case file_info.read(directory) {
    Ok(found) ->
      Ok(
        int.to_string(found.major_device)
        <> "-"
        <> int.to_string(found.minor_device)
        <> "-"
        <> int.to_string(found.inode),
      )
    Error(error) -> Error(albedo_file.describe(file_info.reason(error)))
  }
}

/// The legacy directory `workspace` falls back to, if it has one. It may be
/// a link, but only to another legacy directory directly under `memories`:
/// a link into `.v2` would let fallback recovery race writes to a hashed
/// directory under a different lock, and a link elsewhere would adopt
/// files that are not this home's memory. Such a link is refused.
fn legacy_directory(workspace: String) -> Result(Option(String), String) {
  use <- bool.guard(!legacy_name(legacy_slug(workspace)), Ok(None))
  let dir = legacy_root(workspace)
  case file_info.read_link(dir) {
    Error(file_info.Missing) -> Ok(None)
    Error(file_info.Unreadable(reason)) -> Error(albedo_file.describe(reason))
    Ok(found) ->
      case found.kind {
        file_info.Directory -> Ok(Some(dir))
        file_info.Symlink -> legacy_alias(dir)
        _ -> Ok(None)
      }
  }
}

/// `link`, when the legacy directory it names is a directory, not a link,
/// directly under `memories`, whose name is a legacy slug: never `.v2` or a
/// directory memory did not name.
fn legacy_alias(link: String) -> Result(Option(String), String) {
  let refused = "legacy memory directory links outside the legacy directories"
  let memories = albedo_file.canonicalize(join([settings.home(), "memories"]))
  case memories, albedo_file.canonicalize(link) {
    Ok(memories), Ok(target) -> {
      let name = albedo_file.basename(target)
      let directory = case file_info.read_link(target) {
        Ok(found) -> found.kind == file_info.Directory
        Error(_) -> False
      }
      case
        albedo_file.dirname(target) == memories
        && legacy_name(name)
        && directory
      {
        // The link's own spelling is kept: the legacy lock is keyed by the
        // directory's identity, which every spelling shares.
        True -> Ok(Some(link))
        False -> Error(refused)
      }
    }
    _, _ -> Error(refused)
  }
}

/// Directory name under `memories/.v2/` for `workspace`: up to 180 ASCII
/// characters from its legacy slug followed by `-` and the first 16
/// lowercase hex characters of its SHA-256 digest.
///
/// The workspace is hashed exactly as the daemon keys it, which keeps a local
/// path verbatim (`location.parse`). Folding `..` or separators lexically
/// could merge distinct directories: `/ws/link/../project` is not
/// `/ws/project` when `link` is a symbolic link elsewhere. Two spellings of
/// one directory therefore keep separate memories, as sessions keep them
/// separate.
pub fn slug(workspace: String) -> String {
  let short_hash =
    digest.sha256(<<workspace:utf8>>)
    |> digest.hex
    |> scalars.take(16)
    |> string.lowercase
  let prefix = scalars.take(legacy_slug(workspace), 180)
  case prefix {
    "" -> "workspace-" <> short_hash
    _ -> prefix <> "-" <> short_hash
  }
}

/// Whether `name` can be a legacy directory's: a nonempty legacy slug of at
/// most 255 bytes, which no hidden name such as `.v2` is.
fn legacy_name(name: String) -> Bool {
  name != ""
  && string.code_unit_size(name) <= 255
  && bytes_all(<<name:utf8>>, fn(byte) {
    { byte >= 0x30 && byte <= 0x39 }
    || { byte >= 0x41 && byte <= 0x5a }
    || { byte >= 0x61 && byte <= 0x7a }
    || byte == 0x2d
  })
}

/// Every character other than an ASCII letter or digit becomes `-`.
fn legacy_slug(workspace: String) -> String {
  workspace
  |> string.to_utf_codepoints
  |> list.map(fn(codepoint) {
    case string.utf_codepoint_to_int(codepoint) {
      c if c >= 0x30 && c <= 0x39 -> string.from_utf_codepoints([codepoint])
      c if c >= 0x41 && c <= 0x5a -> string.from_utf_codepoints([codepoint])
      c if c >= 0x61 && c <= 0x7a -> string.from_utf_codepoints([codepoint])
      _ -> "-"
    }
  })
  |> string.concat
}

/// Before the first write to a workspace whose hashed directory is missing,
/// copies its legacy directory's memory, journal, receipts, and transfer
/// manifests into a fresh directory and renames that into place, so the
/// hashed directory either holds every legacy file or does not exist. The
/// legacy directory stays untouched for an older daemon to read. The copy
/// holds the legacy directory's lock, so another workspace sharing it cannot
/// finish an import there between copying `memory.md` and its receipt.
///
/// Only the files `adopted_files` names are copied, each looked up by the
/// name readers use, read within its bound through `albedo_file.read_within`,
/// and each `.imports` receipt is decoded before it is copied; the copy
/// writes the bytes that were checked. Such a file that is a link, not a
/// regular file, too large, or a receipt that does not decode refuses the
/// adoption and so the write, leaving the legacy directory as it was; reads
/// keep falling back to it. Anything else in the legacy directory is left
/// behind.
///
/// The staging directory is created exclusively, after removing stages an
/// interrupted adoption of this workspace left behind; the workspace lock
/// is held, so none of them is in use. Each copied file and directory is
/// synced before the rename, and `.v2` after it, so a host crash cannot
/// leave a hashed directory that hides legacy files it lacks.
pub fn adopt(
  workspace: String,
  payloads: fn(List(String)) -> List(String),
  validate_receipt: fn(BitArray) -> Result(Nil, String),
  limits: AdoptLimits,
) -> Result(Nil, String) {
  let hashed = hashed_root(workspace)
  case file_info.read(hashed) {
    Error(file_info.Missing) -> {
      use found <- result.try(legacy_directory(workspace))
      case found {
        None -> Ok(Nil)
        Some(legacy) ->
          adopt_from(hashed, legacy, payloads, validate_receipt, limits)
      }
    }
    _ -> Ok(Nil)
  }
}

fn adopt_from(
  hashed: String,
  legacy: String,
  payloads: fn(List(String)) -> List(String),
  validate_receipt: fn(BitArray) -> Result(Nil, String),
  limits: AdoptLimits,
) -> Result(Nil, String) {
  let parent = albedo_file.dirname(hashed)
  let prefix = albedo_file.basename(hashed) <> ".adopting-"
  use _ <- result.try(ensure_path(parent))
  use _ <- result.try(discard_stages(parent, prefix))
  let staging = join([parent, prefix <> ids.random_hex(8)])
  use _ <- result.try(
    albedo_file.make_directory(staging)
    |> result.map_error(fn(error) { albedo_file.describe(error.reason) }),
  )
  let subdirectories = [
    join([staging, "journal"]),
    join([staging, ".transfers"]),
  ]
  let copied = {
    use <- holding_legacy(legacy)
    use files <- result.try(adopted_files(legacy, payloads))
    use _ <- result.try(
      list.try_each(subdirectories, fn(directory) {
        albedo_file.make_directory(directory)
        |> result.map_error(fn(error) { albedo_file.describe(error.reason) })
      }),
    )
    use _ <- result.try(
      list.try_each(files, fn(file) {
        copy_entry(legacy, file.0, file.1, staging, validate_receipt, limits)
      }),
    )
    use _ <- result.try(list.try_each(subdirectories, sync_directory))
    use _ <- result.try(sync_directory(staging))
    use _ <- result.try(
      albedo_file.move(staging, hashed)
      |> result.map_error(fn(error) { albedo_file.describe(error.reason) }),
    )
    sync_directory(parent)
  }
  case copied {
    Ok(Nil) -> Ok(Nil)
    Error(reason) -> {
      let _deleted = albedo_file.delete_tree(staging)
      Error(reason)
    }
  }
}

/// Removes the stages earlier adoptions of one workspace left in `parent`.
fn discard_stages(parent: String, prefix: String) -> Result(Nil, String) {
  case file_info.list(parent) {
    Error(error) -> Error(albedo_file.describe(file_info.reason(error)))
    Ok(names) ->
      names
      |> list.filter(string.starts_with(_, prefix))
      |> list.try_each(fn(name) {
        albedo_file.delete_tree(join([parent, name]))
        |> result.map_error(fn(error) { albedo_file.describe(error.reason) })
      })
  }
}

/// The files adoption copies from `legacy`, by the relative names memory
/// reads them under: each file `payloads` finds and its `.imports` receipt,
/// and each transfer manifest. Each is then looked up by that name, as a
/// reader looks it up, rather than matched against a directory listing, and
/// copied under that name. A file system that folds case hands a lookup of
/// `memory.md` a file listed as `MEMORY.MD`; a reader reads it, so adoption
/// copies it too, as `memory.md`.
///
/// Journal days and manifests are found by listing their directories. A day
/// counts when a listed name is `<date>.md` or `<date>.md.imports` exactly,
/// as reads find days, so a day listed only as `<date>.MD` is neither read
/// nor adopted. A manifest is looked up under its lowercase name, the name
/// imports look it up by.
fn adopted_files(
  legacy: String,
  payloads: fn(List(String)) -> List(String),
) -> Result(List(#(String, Entry)), String) {
  use journal <- result.try(legacy_listing(legacy, "journal"))
  use transfers <- result.try(legacy_listing(legacy, ".transfers"))
  let files =
    payloads(journal)
    |> list.flat_map(fn(file) {
      [#(file, Payload), #(file <> ".imports", ImportReceipt)]
    })
  let manifests =
    transfers
    |> list.filter_map(manifest_name)
    |> list.unique
    |> list.map(fn(name) { #(".transfers/" <> name, Manifest) })
  Ok(list.append(files, manifests))
}

/// The lowercase name a `.transfers` entry is looked up under, when it is a
/// SHA-256 digest in hex.
fn manifest_name(name: String) -> Result(String, Nil) {
  let lower = string.lowercase(name)
  case string.code_unit_size(lower) == 64 && is_lower_hex(lower) {
    True -> Ok(lower)
    False -> Error(Nil)
  }
}

fn is_lower_hex(text: String) -> Bool {
  <<text:utf8>>
  |> bytes_all(fn(byte) {
    { byte >= 0x30 && byte <= 0x39 } || { byte >= 0x61 && byte <= 0x66 }
  })
}

fn bytes_all(bytes: BitArray, check: fn(Int) -> Bool) -> Bool {
  case bytes {
    <<byte, rest:bytes>> -> check(byte) && bytes_all(rest, check)
    _ -> True
  }
}

/// Whether the subdirectory `relative` of the legacy directory `legacy` is
/// present. When it is, it must be a directory, not a link: through a link
/// to another memory directory, reads would recover and adoption would copy
/// that directory's files under this one's lock.
fn legacy_subdirectory(
  legacy: String,
  relative: String,
) -> Result(Bool, String) {
  case file_info.read_link(join([legacy, relative])) {
    Error(file_info.Missing) -> Ok(False)
    Ok(found) if found.kind == file_info.Directory -> Ok(True)
    Ok(_) -> Error("legacy memory " <> relative <> " is not a directory")
    Error(file_info.Unreadable(reason)) -> Error(albedo_file.describe(reason))
  }
}

/// The names in the subdirectory `relative` of `legacy`, none when it is
/// missing.
fn legacy_listing(
  legacy: String,
  relative: String,
) -> Result(List(String), String) {
  use present <- result.try(legacy_subdirectory(legacy, relative))
  use <- bool.guard(!present, Ok([]))
  case file_info.list(join([legacy, relative])) {
    Ok(names) -> Ok(names)
    Error(file_info.Missing) -> Ok([])
    Error(file_info.Unreadable(reason)) -> Error(albedo_file.describe(reason))
  }
}

/// Copies the legacy file `relative`, looked up by that name, to the same
/// name under `staging`, synced. A missing file is skipped.
fn copy_entry(
  from: String,
  relative: String,
  entry: Entry,
  staging: String,
  validate_receipt: fn(BitArray) -> Result(Nil, String),
  limits: AdoptLimits,
) -> Result(Nil, String) {
  let limit = entry_limit(entry, limits)
  case file_info.read_link(join([from, relative])) {
    Error(file_info.Missing) -> Ok(Nil)
    Error(file_info.Unreadable(reason)) -> Error(albedo_file.describe(reason))
    Ok(found) if found.kind == file_info.Regular ->
      copy_regular_entry(
        from,
        relative,
        entry,
        limit,
        staging,
        validate_receipt,
        limits.receipt_too_large,
      )
    Ok(_) -> Error(refused_entry(relative, "is not a regular file"))
  }
}

fn entry_limit(entry: Entry, limits: AdoptLimits) -> Int {
  case entry {
    Payload -> limits.max_file
    ImportReceipt -> limits.max_receipt
    Manifest -> 32
  }
}

fn refused_entry(relative: String, why: String) -> String {
  "legacy memory " <> relative <> " " <> why
}

fn copy_regular_entry(
  from: String,
  relative: String,
  entry: Entry,
  limit: Int,
  staging: String,
  validate_receipt: fn(BitArray) -> Result(Nil, String),
  receipt_too_large: String,
) -> Result(Nil, String) {
  use bytes <- result.try(read_legacy_entry(
    from,
    relative,
    entry,
    limit,
    receipt_too_large,
  ))
  use _ <- result.try(case entry {
    ImportReceipt -> validate_receipt(bytes)
    Payload | Manifest -> Ok(Nil)
  })
  albedo_file.replace(join([staging, relative]), bytes, sync: True, mode: None)
  |> result.map_error(fn(error) { albedo_file.describe(error.reason) })
}

fn read_legacy_entry(
  from: String,
  relative: String,
  entry: Entry,
  limit: Int,
  receipt_too_large: String,
) -> Result(BitArray, String) {
  case albedo_file.read_within(from, relative, limit) {
    Ok(bytes) -> Ok(bytes)
    Error(albedo_file.TooLarge) if entry == ImportReceipt ->
      Error(receipt_too_large)
    Error(albedo_file.TooLarge) ->
      Error(refused_entry(relative, "is too large"))
    Error(albedo_file.Unreadable(reason)) -> Error(albedo_file.describe(reason))
    Error(_) -> Error(refused_entry(relative, "is not a regular file"))
  }
}

fn sync_directory(directory: String) -> Result(Nil, String) {
  albedo_file.sync_directory(directory)
  |> result.map_error(fn(failed) { albedo_file.describe(failed.error.reason) })
}

/// The parts joined as one path, each later part under the one before.
pub fn join(parts: List(String)) -> String {
  case parts {
    [] -> ""
    [first, ..rest] -> list.fold(rest, first, albedo_file.join)
  }
}

pub fn ensure_path(dir: String) -> Result(Nil, String) {
  albedo_file.ensure_directory(dir)
  |> result.map_error(fn(error) { albedo_file.describe(error.reason) })
}

/// Serializes cooperating callers on one workspace root within the daemon.
/// The lock waits for its turn, so it is never refused; a caller's exit
/// releases it.
pub fn with_lock(
  root: String,
  run: fn() -> Result(a, String),
) -> Result(a, String) {
  albedo_file.with_lock(root, albedo_file.Forever, run)
  |> result.replace_error("memory workspace lock unavailable")
  |> result.flatten
}
