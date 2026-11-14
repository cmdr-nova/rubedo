//// What a source file looked like when it was read, for telling whether it
//// changed since: its identity (kind, size, times, inode, mode) and a hash
//// of its first bytes. The access time is left out, so reading a file does
//// not change its fingerprint.

import albedo/harness/file_info
import albedo/harness/sdk/digest
import albedo/harness/sdk/file
import gleam/erlang/atom.{type Atom}

pub type Fingerprint {
  /// A regular file: its identity and the SHA-256 of at most `limit + 1`
  /// bytes, or `Error(Nil)` when those could not be read.
  Contents(identity: file_info.Info, digest: Result(BitArray, Nil))
  /// Something other than a regular file.
  NotRegular(identity: file_info.Info)
  /// The path could not be inspected.
  Unavailable(reason: Atom)
}

/// The identity of whatever `path` names, following links.
pub fn identity(path: String) -> Result(file_info.Info, Atom) {
  file_info.read(path)
}

/// `path`'s identity and the hash of its first `limit + 1` bytes, so a file
/// that grows past `limit` still changes its fingerprint.
pub fn fingerprint(path: String, limit: Int) -> Fingerprint {
  case file_info.read(path) {
    Ok(file_info.Info(kind: file_info.Regular, ..) as info) ->
      Contents(info, hash_prefix(path, limit + 1))
    Ok(info) -> NotRegular(info)
    Error(reason) -> Unavailable(reason)
  }
}

fn hash_prefix(path: String, limit: Int) -> Result(BitArray, Nil) {
  case file.read_prefix(path, limit) {
    Ok(bytes) -> Ok(digest.sha256(bytes))
    Error(_) -> Error(Nil)
  }
}
