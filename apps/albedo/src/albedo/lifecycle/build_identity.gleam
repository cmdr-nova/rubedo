//// The content digest of this daemon's own build: SHA-256 over the sorted
//// relative paths and bytes of every regular file under every runtime app's
//// `ebin/` and `priv/` trees, symlinks followed, or the builder's sealed
//// sidecar. The CLI hashes its candidate build with the same recipe
//// (cli/internal/entrypoint/build_identity.go). The shared fixture in
//// apps/albedo/test/fixtures/build-digest pins the two implementations together.

import albedo/composition/extension_cache
import albedo/composition/extensions
import albedo_bytes/digest
import albedo_file
import gleam/bit_array
import gleam/crypto
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/io
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/string

const seal_name = ".build-digest-v2"

/// Capture once for the VM's life, before code-cache relocation. Even an
/// unreadable build stays unknown rather than acquiring a later tree's identity.
pub fn build_digest() -> String {
  case get_term(memo_key(), "uninitialized") {
    "uninitialized" -> {
      let digest = compute()
      let _ = put_term(memo_key(), digest)
      digest
    }
    digest -> digest
  }
}

/// The albedo app directory, when the code server knows it.
pub fn app_dir() -> Result(String, Nil) {
  let found = lib_dir(atom.create("albedo"))
  case decode.run(found, decode.list(decode.int)) {
    Ok(_) -> Ok(characters_to_binary(found))
    Error(_) -> Error(Nil)
  }
}

/// A v2 seal contains exactly 64 lowercase hexadecimal digits and a newline.
/// Old root-only seals are ignored. Seals are trusted builder output, not a
/// check against later edits: mutable copies must discard them before editing.
pub fn read_seal(app_dir: String) -> Result(String, Nil) {
  case read_head(app_dir) {
    Ok(<<sealed:bytes-size(64), "\n">>) -> {
      use sealed <- result.try(bit_array.to_string(sealed))
      case valid_digest(sealed) {
        True -> Ok(sealed)
        False -> Error(Nil)
      }
    }
    _ -> Error(Nil)
  }
}

fn compute() -> String {
  case app_dir() {
    Error(Nil) -> ""
    Ok(app_dir) ->
      case read_seal(app_dir) {
        Ok(sealed) -> sealed
        Error(Nil) -> tree_digest(app_dir)
      }
  }
}

/// The first 66 bytes of the seal, read without loading a larger file.
fn read_head(app_dir: String) -> Result(BitArray, Nil) {
  case open(join(app_dir, seal_name), [Read, Raw, Binary]) {
    Error(_) -> Error(Nil)
    Ok(file) -> {
      let head = read(file, 66)
      let _ = close(file)
      decode.run(head, ok_bytes()) |> result.replace_error(Nil)
    }
  }
}

fn valid_digest(text: String) -> Bool {
  text
  |> string.to_graphemes
  |> list.all(fn(character) { string.contains("0123456789abcdef", character) })
}

/// Seal only after every application's files and helper fixups are final.
/// Invalidate previous sidecars first; write the cache, then publish the seal.
pub fn seal_build(app_dir: String) -> Result(Nil, String) {
  use _ <- result.try(remove_seal(join(app_dir, seal_name)))
  use _ <- result.try(remove_seal(join(app_dir, ".build-digest")))
  extension_cache.clear(app_dir)
  case tree_digest(app_dir) {
    "" -> Error("unreadable_build")
    digest -> {
      case extension_cache.write(app_dir, digest, extensions.declared) {
        Ok(Nil) -> Nil
        Error(reason) ->
          io.println_error(
            "extension cache not written: " <> string.inspect(reason),
          )
      }
      albedo_file.replace(
        join(app_dir, seal_name),
        <<digest:utf8, "\n">>,
        sync: False,
        mode: None,
      )
      |> result.replace_error("build digest not written")
    }
  }
}

fn remove_seal(path: String) -> Result(Nil, String) {
  let removed = delete(path)
  case removed == atom.to_dynamic(atom.create("ok")) {
    True -> Ok(Nil)
    False ->
      case decode.run(removed, decode.at([1], atom.decoder())) {
        Ok(reason) ->
          case reason == atom.create("enoent") {
            True -> Ok(Nil)
            False -> Error("cannot remove build seal")
          }
        Error(_) -> Error("cannot remove build seal")
      }
  }
}

/// Hash the runtime output containing `app_dir`, including its dependencies.
/// A missing albedo ebin or unreadable output fails the identity.
pub fn tree_digest(app_dir: String) -> String {
  case read_file_info(join(app_dir, "ebin")) {
    Ok(info) ->
      case info_type(info) {
        "directory" -> applications_digest(dirname(app_dir))
        _ -> ""
      }
    Error(_) -> ""
  }
}

/// The digest of every application in the build `output`, the directory
/// that holds albedo's app beside its dependencies' (`<output>/<app>/ebin`):
/// each app's `ebin` and `priv` trees, by paths that start with the app's
/// name, or `""` when a path cannot be read. A sealed build's extension
/// cache holds functions of any of these applications, so it is keyed on
/// all of them, as is the build identity. The seal and
/// cache sidecars sit beside `ebin`, so they are never hashed.
pub fn applications_digest(output: String) -> String {
  case list_dir(output) {
    Error(_) -> ""
    Ok(names) -> {
      let roots =
        list.try_fold(names, [], fn(roots, name) {
          let name = characters_to_binary(name)
          let app = join(output, name)
          case read_file_info(join(app, "ebin")) {
            Ok(info) ->
              case info_type(info) {
                "directory" ->
                  Ok([
                    #(join(app, "ebin"), name <> "/ebin"),
                    #(join(app, "priv"), name <> "/priv"),
                    ..roots
                  ])
                _ -> Ok(roots)
              }
            Error(reason) ->
              case
                list.contains(
                  [atom.create("enoent"), atom.create("enotdir")],
                  reason,
                )
              {
                True -> Ok(roots)
                False -> Error(Nil)
              }
          }
        })
      case roots {
        Ok([]) | Error(Nil) -> ""
        Ok(roots) -> digest_roots(roots)
      }
    }
  }
}

/// The digest of every regular file below each root, named by the root's
/// relative name and its path below the root.
fn digest_roots(roots: List(#(String, String))) -> String {
  case list.try_fold(roots, [], build_files) {
    Ok(files) ->
      files
      |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
      |> hash_files(crypto.new_hasher(crypto.Sha256))
    Error(Nil) -> ""
  }
}

/// Every regular file below `root`, as relative and absolute paths, added to
/// `files`.
fn build_files(
  files: List(#(String, String)),
  root: #(String, String),
) -> Result(List(#(String, String)), Nil) {
  let #(root, relative) = root
  case read_file_info(root) {
    Ok(info) ->
      case info_type(info) {
        "directory" -> walk(root, relative, files, 0)
        _ -> Ok(files)
      }
    Error(reason) ->
      case reason == atom.create("enoent") {
        True -> Ok(files)
        False -> Error(Nil)
      }
  }
}

fn walk(
  directory: String,
  relative: String,
  files: List(#(String, String)),
  depth: Int,
) -> Result(List(#(String, String)), Nil) {
  use _ <- result.try(case depth > 256 {
    True -> Error(Nil)
    False -> Ok(Nil)
  })
  use names <- result.try(list_dir(directory) |> result.replace_error(Nil))
  list.map(names, characters_to_binary)
  |> list.filter(fn(name) {
    relative != "albedo/priv/python" || name != ".venv"
  })
  |> list.try_fold(files, fn(files, name) {
    let path = join(directory, name)
    let child = relative <> "/" <> name
    case read_file_info(path) {
      Error(_) -> Error(Nil)
      Ok(info) ->
        case info_type(info) {
          "directory" -> walk(path, child, files, depth + 1)
          "regular" -> Ok([#(child, path), ..files])
          _ -> Ok(files)
        }
    }
  })
}

fn hash_files(files: List(#(String, String)), hasher: crypto.Hasher) -> String {
  case files {
    [] -> digest.hex(crypto.digest(hasher))
    [#(relative, path), ..rest] ->
      case read_file(path) {
        Ok(bytes) ->
          hasher
          |> crypto.hash_chunk(<<relative:utf8>>)
          |> crypto.hash_chunk(bytes)
          |> hash_files(rest, _)
        Error(_) -> ""
      }
  }
}

/// Field 2 of OTP's `#file_info{}` record.
fn info_type(info: Dynamic) -> String {
  decode.run(info, decode.at([2], atom.decoder()))
  |> result.map(atom.to_string)
  |> result.unwrap("")
}

/// `{ok, Bytes}`.
fn ok_bytes() -> decode.Decoder(BitArray) {
  use tag <- decode.field(0, atom.decoder())
  use bytes <- decode.field(1, decode.bit_array)
  case atom.to_string(tag) {
    "ok" -> decode.success(bytes)
    _ -> decode.failure(bytes, "ok")
  }
}

fn memo_key() -> Atom {
  atom.create("albedo_build_digest")
}

type File

type Mode {
  Read
  Raw
  Binary
}

@external(erlang, "code", "lib_dir")
fn lib_dir(app: Atom) -> Dynamic

@external(erlang, "unicode", "characters_to_binary")
fn characters_to_binary(characters: Dynamic) -> String

@external(erlang, "filename", "join")
fn join(directory: String, name: String) -> String

@external(erlang, "filename", "dirname")
fn dirname(path: String) -> String

@external(erlang, "file", "open")
fn open(path: String, modes: List(Mode)) -> Result(File, Dynamic)

@external(erlang, "file", "read")
fn read(file: File, size: Int) -> Dynamic

@external(erlang, "file", "close")
fn close(file: File) -> Dynamic

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(BitArray, Dynamic)

@external(erlang, "file", "read_file_info")
fn read_file_info(path: String) -> Result(Dynamic, Atom)

@external(erlang, "file", "list_dir")
fn list_dir(directory: String) -> Result(List(Dynamic), Dynamic)

@external(erlang, "persistent_term", "get")
fn get_term(key: Atom, default: String) -> String

@external(erlang, "persistent_term", "put")
fn put_term(key: Atom, value: String) -> Dynamic

@external(erlang, "file", "delete")
fn delete(path: String) -> Dynamic
