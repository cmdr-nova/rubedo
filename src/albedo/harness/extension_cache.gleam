//// The installed extension declarations of a sealed build, decoded instead
//// of calling every extension's constructor on boot. Functions in the term
//// refer to the sealed beams by module, index, and checksum, so the cache is
//// only read beside the exact build seal it was written with.

import albedo/harness/sdk/term_codec
import albedo_protect
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/charlist.{type Charlist}
import gleam/list
import gleam/result

const cache_name = ".extensions.etf"

const seal_name = ".build-digest"

/// Names a declaration must not capture: the cache is written only when two
/// constructions under different values for all of them agree.
const environment = [
  "HOME", "ALBEDO_HOME", "USER", "PATH", "TMPDIR", "XDG_CONFIG_HOME",
]

/// Why `write` left the cache unwritten.
pub type WriteError {
  /// A declaration captured the environment, so the cache file was removed.
  EnvironmentDependent
  /// The cache file could not be written, with `file:write_file/2`'s reason.
  NotWritten(reason: Dynamic)
}

/// The declarations cached beside this build's seal. A missing seal or
/// cache, or a cache written for another seal, is an error.
pub fn load() -> Result(config, Nil) {
  use app_dir <- result.try(app_dir())
  case
    read_file(join(app_dir, seal_name)),
    read_file(join(app_dir, cache_name))
  {
    Ok(<<digest:bytes-size(64), "\n">>), Ok(cached) -> {
      // The cache holds functions of the sealed beams, which `safe` decoding
      // refuses while their modules are not yet loaded.
      use term <- result.try(
        albedo_protect.attempt(fn() { binary_to_term(cached) })
        |> result.replace_error(Nil),
      )
      case term_codec.tuple(term) {
        Ok([cached_digest, config]) ->
          case term_codec.binary(cached_digest) == Ok(digest) {
            True -> Ok(coerce(config))
            False -> Error(Nil)
          }
        _ -> Error(Nil)
      }
    }
    _, _ -> Error(Nil)
  }
}

/// Writes the cache for `digest` into `app_dir` when two calls of
/// `construct` under different user environments agree. A declaration that
/// captured HOME, PATH, or the like is left uncached. The environment is
/// restored before this returns. When `construct` crashes, the environment
/// is restored and then this panics with the crash.
pub fn write(
  app_dir: String,
  digest: String,
  construct: fn() -> config,
) -> Result(Nil, WriteError) {
  let saved =
    list.map(environment, fn(name) {
      let name = charlist.from_string(name)
      #(name, os_getenv(name))
    })
  let constructed = fn(tag) {
    list.each(environment, fn(name) {
      let _ =
        os_putenv(
          charlist.from_string(name),
          charlist.from_string("/albedo-seal-" <> tag <> "/" <> name),
        )
      Nil
    })
    construct()
  }
  let built =
    albedo_protect.attempt(fn() { #(constructed("a"), constructed("b")) })
  list.each(saved, restore)
  let #(first, second) = case built {
    Ok(pair) -> pair
    Error(crash) -> panic as { "extension construction crashed: " <> crash }
  }
  let file = join(app_dir, cache_name)
  case first == second {
    True -> {
      let written = write_file(file, term_to_binary(#(digest, first)))
      case written == atom.to_dynamic(atom.create("ok")) {
        True -> Ok(Nil)
        False ->
          Error(NotWritten(
            decode.run(written, decode.at([1], decode.dynamic))
            |> result.unwrap(written),
          ))
      }
    }
    False -> {
      let _ = delete(file)
      Error(EnvironmentDependent)
    }
  }
}

fn app_dir() -> Result(String, Nil) {
  let found = lib_dir(atom.create("albedo"))
  case decode.run(found, decode.list(decode.int)) {
    Ok(_) -> Ok(characters_to_binary(found))
    Error(_) -> Error(Nil)
  }
}

/// Puts back a value `os:getenv/1` answered: a character list, or `false`
/// for an unset variable.
fn restore(entry: #(Charlist, Dynamic)) -> Nil {
  let #(name, value) = entry
  let _ = case value == atom.to_dynamic(atom.create("false")) {
    True -> os_unsetenv(name)
    False -> os_putenv(name, coerce(value))
  }
  Nil
}

@external(erlang, "code", "lib_dir")
fn lib_dir(app: atom.Atom) -> Dynamic

@external(erlang, "unicode", "characters_to_binary")
fn characters_to_binary(characters: Dynamic) -> String

@external(erlang, "filename", "join")
fn join(directory: String, name: String) -> String

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(BitArray, Dynamic)

@external(erlang, "file", "write_file")
fn write_file(path: String, bytes: BitArray) -> Dynamic

@external(erlang, "file", "delete")
fn delete(path: String) -> Dynamic

@external(erlang, "erlang", "term_to_binary")
fn term_to_binary(value: a) -> BitArray

@external(erlang, "erlang", "binary_to_term")
fn binary_to_term(bytes: BitArray) -> Dynamic

@external(erlang, "os", "getenv")
fn os_getenv(name: Charlist) -> Dynamic

@external(erlang, "os", "putenv")
fn os_putenv(name: Charlist, value: Charlist) -> Dynamic

@external(erlang, "os", "unsetenv")
fn os_unsetenv(name: Charlist) -> Dynamic

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: Dynamic) -> a
